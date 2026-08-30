#!/usr/bin/env perl
#
# omarchy-global-menu bridge
#
# Zero-dependency AT-SPI sidecar for the Omarchy global-menu bar widget.
# Pure Perl core only (IO::Socket::UNIX, POSIX, Fcntl) -- the D-Bus client
# is a hand-rolled implementation of the wire protocol so nothing extra
# needs to be installed on a stock Omarchy box (perl is already a
# dependency of the omarchy package itself).
#
# What it does:
#   1. Tracks the focused Hyprland window (polling `hyprctl activewindow`).
#   2. Walks the focused application's Linux accessibility tree (AT-SPI /
#      org.a11y) looking for a menu bar and serializes it to
#      <state-dir>/active.json for the QML bar widget.
#   3. Reads activation requests from <state-dir>/activate (a FIFO) and
#      dispatches them back to the application via AT-SPI Action.DoAction.
#
# The widget degrades gracefully: no tree, no menus -> the widget can still
# render the focused application's name. The bridge never touches the shell.

use strict;
use warnings;
use IO::Socket::UNIX;
use Fcntl qw(:DEFAULT LOCK_EX LOCK_NB);

my $STATE_DIR = $ENV{XDG_CACHE_HOME} ? "$ENV{XDG_CACHE_HOME}/omarchy-global-menu"
                                     : "$ENV{HOME}/.cache/omarchy-global-menu";
my $ACTIVE_FILE = "$STATE_DIR/active.json";
my $ACTIVATE_FIFO = "$STATE_DIR/activate";

my $SCAN_INTERVAL  = 1.5;
my $FOCUS_INTERVAL = 0.3;
my $MAX_NODES = 500;
my $MAX_DEPTH = 8;
my $WALK_TIMEOUT = 4;

my $serial = 0;
my $session_sock;
my $a11y_sock;

# ----------------------------------------------------------------------------
# helpers
# ----------------------------------------------------------------------------

sub debug { print STDERR "[" . scalar(localtime) . "] @_\n" }

sub align_to { my ($off, $a) = @_; return (($a - ($off % $a)) % $a) }

sub now { return time() }

my $g_serial = 0;

sub json_str {
  my ($s) = @_;
  $s = '' unless defined $s;
  $s =~ s/\\/\\\\/g;
  $s =~ s/"/\\"/g;
  $s =~ s/\r/\\r/g;
  $s =~ s/\n/\\n/g;
  $s =~ s/\t/\\t/g;
  $s =~ s/[\x00-\x1f]/sprintf("\\u%04x", ord $&)/ge;
  return '"' . $s . '"';
}

sub write_all {
  my ($fh, $data) = @_;
  my $off = 0;
  while ($off < length($data)) {
    my $n = syswrite($fh, $data, length($data) - $off, $off);
    return 0 unless defined $n && $n > 0;
    $off += $n;
  }
  return 1;
}

sub recv_n {
  my ($sock, $n, $timeout) = @_;
  $timeout //= 3;
  my $buf = '';
  my $due = time() + $timeout;
  while (length($buf) < $n) {
    my $left = $due - time();
    die "dbus read timeout (need $n bytes)\n" if $left <= 0;
    my $rin = '';
    vec($rin, fileno($sock), 1) = 1;
    my $ready = select($rin, undef, undef, $left);
    die "dbus read timeout (need $n bytes)\n" unless $ready && $ready > 0;
    my $r = sysread($sock, my $chunk, $n - length($buf));
    die "dbus read error: $!\n" unless defined $r;
    die "dbus connection closed\n" if $r == 0;
    $buf .= $chunk;
  }
  return $buf;
}

# ----------------------------------------------------------------------------
# D-Bus marshalling (little-endian, Linux)
# ----------------------------------------------------------------------------

# alignment of a basic type
sub align_of {
  my ($t) = @_;
  return 1 if $t eq 'y' || $t eq 'g';
  return 8 if $t eq 'x' || $t eq 't' || $t eq 'd';
  return 1 if $t eq 'v';
  return 1 if $t eq '(' || $t eq '{';
  return 4;   # b u i s o h n q
}

sub marshal_one {
  my ($t, $val) = @_;
  if    ($t eq 'y') { return pack('C', $val & 0xff) }
  elsif ($t eq 'b') { return pack('V', $val ? 1 : 0) }
  elsif ($t eq 'u') { return pack('V', $val) }
  elsif ($t eq 'i') { return pack('l<', $val) }
  elsif ($t eq 's' || $t eq 'o') { return pack('V', length($val)) . $val . "\0" }
  elsif ($t eq 'g') { return pack('C', length($val)) . $val . "\0" }
  die "marshal_one: unsupported '$t'";
}

# Split a marshalled complex signature into (type, sig_string) pairs.
# Only handles the tiny subset we emit: flat sequences and simple arrays.
sub split_sig {
  my ($sig) = @_;
  my @out;
  my $i = 0;
  while ($i < length $sig) {
    my $c = substr($sig, $i, 1);
    if ($c eq 'a') {
      my $inner = substr($sig, $i + 1, 1);
      push @out, [ 'arr', 'a' . $inner ];
      $i += 2;
    } else {
      push @out, [ $c, $c ];
      $i += 1;
    }
  }
  return @out;
}

sub marshal_body {
  my ($sig, @vals) = @_;
  my @parts = split_sig($sig);
  my @bytes;
  my $off = 0;
  my $vi = 0;
  my $elen;   # element length for 'arr' containers

  for my $p (@parts) {
    my ($kind, $s) = @$p;
    my $al;
    if ($kind eq 'arr') {
      $al = 8;                            # array header is 8-aligned
    } else {
      $al = align_of($kind);
    }
    my $pad = align_to($off, $al);
    if ($pad) { push @bytes, "\0" x $pad; $off += $pad }

    if ($kind eq 'arr') {
      my $vt = substr($s, 1, 1);          # inner basic type
      my $va = align_of($vt);
      my $payload = marshal_one($vt, $vals[$vi]);
      my $vp = align_to(length($payload), $va);   # nonsense-unused
      push @bytes, pack('V', length($payload)), $payload;
      $off += 4 + length($payload);
      $vi += 1;
    } else {
      push @bytes, marshal_one($s, $vals[$vi]);
      $off += length($bytes[-1]);
      $vi += 1;
    }
  }
  return join('', @bytes);
}

sub msg_marshal {
  my ($kind, $dst, $path, $iface, $member, $sig, @args) = @_;

  my $body = $sig ? marshal_body($sig, @args) : '';

  # build header fields array (a(yv)): each field = 1-byte code + variant.
  # Ground-truth layout observed from sd-bus on the wire: every field element is
  # padded so the element starts 4-aligned (absolute); path fields use type 'o',
  # member/interface/destination 's', signature 'g'; the signature field is
  # omitted when the body signature is empty.
  my $blob = '';
  my $blob_len = 0;
  my $add_field = sub {
    my ($code, $ftype, $val) = @_;
    # Elements of a(yv) are 8-aligned (verified against sd-bus wire captures:
    # Hello pads 2,2,3; GetRoleName pads 0,4,6).  Absolute alignment is
    # equivalent because the array starts at a fixed 16-byte offset.
    my $pad = align_to($blob_len, 8);
    $blob .= "\0" x $pad;
    $blob_len += $pad;
    $blob .= pack('C', $code) . pack('C', 1) . $ftype . "\0";
    $blob_len += 4;
    if ($ftype eq 'g') {
      $blob .= pack('C', length($val)) . $val . "\0";
      $blob_len += 1 + length($val) + 1;
    } else {
      $blob .= pack('V', length($val)) . $val . "\0";
      $blob_len += 4 + length($val) + 1;
    }
  };
  $add_field->(1, 'o', $path)   if defined $path && length $path;
  $add_field->(3, 's', $member) if defined $member && length $member;
  $add_field->(2, 's', $iface)  if defined $iface && length $iface;
  $add_field->(6, 's', $dst)    if defined $dst && length $dst;
  $add_field->(8, 'g', $sig)    if $sig;

  my $fields_blob = $blob;
  $g_serial = 0 unless defined $g_serial;
  my $serial = ++$g_serial;

  my $hdr;
  $hdr  = pack('C4', 0x6c, $kind, 0, 1);
  $hdr .= pack('V', length($body));
  $hdr .= pack('V', $serial);
  # header-fields array starts right after the fixed 12 bytes (per sd-bus wire
  # capture); elements inside are 4-aligned.
  $hdr .= pack('V', length($fields_blob));
  $hdr .= $fields_blob;
  my $off = 12 + 4 + length($fields_blob);
  my $bpad = align_to($off, 8);
  $hdr .= "\0" x $bpad;

  return [$hdr . $body, $serial];
}

# Parsed message: { kind, serial, error, sig, body }
sub msg_read {
  my ($sock) = @_;
  my $msg = eval {
    my $head = recv_n($sock, 12);
    my $type = unpack('x1C', $head);
    my ($blen, $mserial) = unpack('x4 V2', $head);
    my ($flen) = unpack('V', recv_n($sock, 4));             # fields array at byte 12
    my $fields = recv_n($sock, $flen);
    my $bstart = align_to(16 + $flen, 8);
    recv_n($sock, $bstart) if $bstart;   # pad before body (body is 8-aligned)
    my $body = recv_n($sock, $blen);

    my $foff = 0;
    my %h = ();
    my $sig = '';
    while ($foff + 3 <= length($fields)) {
      my $epad = align_to($foff, 4);   # elements are 4-aligned (absolute => foff since blob @+20)
      $foff += $epad;
      last if $foff >= length($fields);
      my $code = unpack('C', substr($fields, $foff, 1)); $foff += 1;
      my $slen = unpack('C', substr($fields, $foff, 1)); $foff += 1;
      my $fsig = substr($fields, $foff, $slen); $foff += $slen + 1;
      if ($fsig eq 's' || $fsig eq 'o') {
        my $l = unpack('V', substr($fields, $foff, 4)); $foff += 4;
        $h{$code} = substr($fields, $foff, $l); $foff += $l + 1;  # + nul
      } elsif ($fsig eq 'u') {
        $h{$code} = unpack('V', substr($fields, $foff, 4)); $foff += 4;
      } elsif ($fsig eq 'g') {
        my $gl = unpack('C', substr($fields, $foff, 1)); $foff += 1;
        $h{$code} = substr($fields, $foff, $gl); $foff += $gl + 1;  # + nul
      } else {
        last;   # unexpected header value type; bail
      }
      $sig = $h{$code} if $code == 8;
    }

    return { kind => $type, serial => $mserial, reply_serial => $h{5}, error => $h{4}, sig => $sig, body => $body };
  };

  if ($@) {
    # A timed-out/partial read leaves the socket stream unusable. Drop both bus
    # connections so the next scan reconnects from scratch. This is the guard
    # against permanently wedged apps: no single D-Bus call can hang the bridge
    # forever -- a blocked read aborts the scan instead.
    close $a11y_sock   if $a11y_sock;   $a11y_sock   = undef;
    close $session_sock if $session_sock; $session_sock = undef;
    die $@;
  }
  return $msg;
}

# Unmarshal a flat body given signature. Handles: s o u i b y au a(so) (so) v.
sub unmarshal_full {
  my ($sig, $body) = @_;
  return () unless defined $sig && length $sig;
  my @vals;
  my $off = 0;

  # We parse by walking the signature with a recursive-descent on arrays.
  my $pos = 0;
  my @ts = split //, $sig;
  while ($pos < @ts) {
    my $t = $ts[$pos];
    if ($t eq 'a') {
      my $inner = $ts[$pos + 1];
      if ($inner eq '(') {
        # array of struct
        my $off0 = align_to($off, 8);
        if ($off0) { $off = $off0 }
        my ($alen) = unpack('V', substr($body, $off, 4)); $off += 4;
        my $end = $off + $alen;
        my (@elems, $finished);
        while ($off < $end) {
          my $spad = align_to($off, 8);
          if ($spad) { $off += $spad }
          last if $off >= $end;
          my @fields;
          # struct "(so)"
          my $fpad = align_to($off, 4); $off += $fpad;
          my ($slen) = unpack('V', substr($body, $off, 4)); $off += 4;
          push @fields, substr($body, $off, $slen); $off += $slen + 1;
          $fpad = align_to($off, 4); $off += $fpad;
          my ($plen) = unpack('V', substr($body, $off, 4)); $off += 4;
          push @fields, substr($body, $off, $plen); $off += $plen + 1;
          push @elems, \@fields;
          last if @elems >= 100000;
          if (@elems && $off >= $end) { last }
        }
        $off = $end;
        push @vals, \@elems;
        my $close = index($sig, ')', $pos);
        $pos = ($close >= 0) ? $close + 1 : $pos + 2;
        next;
      } else {
        # flat array
        my $off0 = align_to($off, 8);
        if ($off0) { $off = $off0 }
        my ($alen) = unpack('V', substr($body, $off, 4)); $off += 4;
        my $end = $off + $alen;
        my @elems;
        my $ea = align_of($inner);
        while ($off < $end) {
          my $pad = align_to($off, $ea);
          if ($pad) { $off += $pad }
          last if $off >= $end;
          if    ($inner eq 's' || $inner eq 'o') {
            my ($l) = unpack('V', substr($body, $off, 4)); $off += 4;
            push @elems, substr($body, $off, $l); $off += $l + 1;
          } elsif ($inner eq 'u') { push @elems, unpack('V', substr($body, $off, 4)); $off += 4 }
          elsif ($inner eq 'i') { push @elems, unpack('l<', substr($body, $off, 4)); $off += 4 }
          elsif ($inner eq 'y') { push @elems, unpack('C', substr($body, $off, 1)); $off += 1 }
          elsif ($inner eq 'b') { push @elems, unpack('V', substr($body, $off, 4)) != 0; $off += 4 }
          else { last }
          last if @elems >= 100000;
        }
        $off = $end;
        push @vals, \@elems;
        $pos += 2;
        next;
      }
    }
    elsif ($t eq 'v') {
      my $slen = unpack('C', substr($body, $off, 1)); $off += 1;
      my $vs = substr($body, $off, $slen); $off += $slen + 1;
      my ($vt) = split //, $vs;
      my $pad = align_to($off, align_of($vt));
      if ($pad) { $off += $pad }
      my $v;
      if    ($vt eq 's' || $vt eq 'o') { my ($l) = unpack('V', substr($body, $off, 4)); $off += 4; $v = substr($body, $off, $l); $off += $l + 1 }
      elsif ($vt eq 'u') { $v = unpack('V', substr($body, $off, 4)); $off += 4 }
      elsif ($vt eq 'i') { $v = unpack('l<', substr($body, $off, 4)); $off += 4 }
      elsif ($vt eq 'b') { $v = unpack('V', substr($body, $off, 4)) != 0; $off += 4 }
      else { $v = undef }
      push @vals, $v;
      $pos += 1;
      next;
    }
    elsif ($t eq '(') {
      # struct at top level: parse inner basic types until ')'
      my $cl = index($sig, ')', $pos);
      last if $cl < 0;
      my @svals;
      my $si = $pos + 1;
      while ($si < $cl) {
        my $st = substr($sig, $si, 1);
        my $sal = ($st eq 's' || $st eq 'o') ? 4 : ($st eq 'u' || $st eq 'i' || $st eq 'b') ? 4 : 1;
        my $spad = align_to($off, $sal);
        if ($spad) { $off += $spad }
        if    ($st eq 's' || $st eq 'o') { my ($l) = unpack('V', substr($body, $off, 4)); $off += 4; push @svals, substr($body, $off, $l); $off += $l + 1 }
        elsif ($st eq 'u') { push @svals, unpack('V', substr($body, $off, 4)); $off += 4 }
        elsif ($st eq 'i') { push @svals, unpack('l<', substr($body, $off, 4)); $off += 4 }
        elsif ($st eq 'b') { push @svals, unpack('V', substr($body, $off, 4)) != 0; $off += 4 }
        else  { $off += 1; push @svals, undef }
        $si += 1;
      }
      push @vals, \@svals;
      $pos = $cl + 1;
      next;
    }
    else {
      my $al = align_of($t);
      my $pad = align_to($off, $al);
      if ($pad) { $off += $pad }
      if    ($t eq 's' || $t eq 'o') { my ($l) = unpack('V', substr($body, $off, 4)); $off += 4; push @vals, substr($body, $off, $l); $off += $l + 1 }
      elsif ($t eq 'u') { push @vals, unpack('V', substr($body, $off, 4)); $off += 4 }
      elsif ($t eq 'i') { push @vals, unpack('l<', substr($body, $off, 4)); $off += 4 }
      elsif ($t eq 'b') { push @vals, unpack('V', substr($body, $off, 4)) != 0; $off += 4 }
      elsif ($t eq 'y') { push @vals, unpack('C', substr($body, $off, 1)); $off += 1 }
      else { push @vals, undef; $off += 1 }
      $pos += 1;
      next;
    }
  }
  return @vals;
}

# ----------------------------------------------------------------------------
# bus plumbing
# ----------------------------------------------------------------------------

sub bus_connect {
  my ($addr) = @_;
  my $path;
  if ($addr =~ /^unix:path=([^\s,]+)/) { $path = $1 }
  elsif ($addr =~ m{^unix:/}) { $path = $addr }
  else { die "unsupported address: $addr" }

  my $sock = IO::Socket::UNIX->new(Peer => $path, Type => SOCK_STREAM)
    or die "cannot connect $path: $!";

  write_all($sock, "\0");
  my $uid = unpack('H*', sprintf("%d", $<));   # hex of the decimal uid string, e.g. "1000" -> "31303030"
  write_all($sock, "AUTH EXTERNAL $uid\r\n");
  my $resp = '';
  while ($resp !~ /\r\n/) {
    my $c = recv_n($sock, 1);
    die "auth EOF" unless defined $c;
    $resp .= $c;
    die "auth too long" if length($resp) > 4096;
  }
  die "auth rejected: $resp" unless $resp =~ /^OK /;
  write_all($sock, "BEGIN\r\n");
  return $sock;
}

sub msg_call {
  my ($sock, $dest, $path, $iface, $member, $sig, @args) = @_;
  my ($bytes, $req_serial) = @{ msg_marshal(1, $dest, $path, $iface, $member, $sig // '', @args) };
  write_all($sock, $bytes);
  while (1) {
    my $msg = msg_read($sock);
    return undef unless defined $msg;
    next if $msg->{kind} == 4;                       # ignore signals
    next unless defined $msg->{reply_serial} && $msg->{reply_serial} == $req_serial;
    if ($msg->{kind} == 3) { debug "dbus error: " . ($msg->{error} // 'unknown'); return undef }
    return [ $msg->{sig} || '', $msg->{body} || '', $msg ];
  }
}

sub dbus_prop {
  my ($sock, $dest, $path, $iface, $name) = @_;
  my $r = msg_call($sock, $dest, $path, 'org.freedesktop.DBus.Properties', 'Get', 'ss', $iface, $name);
  return undef unless $r;
  my ($sig, $body) = @$r;
  my @v = unmarshal_full($sig, $body);
  return $v[0];
}

sub a11y_call {
  my ($dest, $path, $iface, $member, $sig, @args) = @_;
  return msg_call($a11y_sock, $dest, $path, $iface, $member, $sig || '', @args);
}

sub a11y_children {
  my ($dest, $path) = @_;
  my $r = a11y_call($dest, $path, 'org.a11y.atspi.Accessible', 'GetChildren', '');
  return () unless $r;
  my ($sig, $body) = @$r;
  my @v = unmarshal_full($sig, $body);
  return () unless @v && ref($v[0]) eq 'ARRAY';
  return @{ $v[0] };
}

sub a11y_role_name {
  my ($dest, $path) = @_;
  my $r = a11y_call($dest, $path, 'org.a11y.atspi.Accessible', 'GetRoleName', '');
  return '' unless $r;
  my @v = unmarshal_full($r->[0], $r->[1]);
  return $v[0] // '';
}

sub a11y_name {
  my ($dest, $path) = @_;
  my $v = dbus_prop($a11y_sock, $dest, $path, 'org.a11y.atspi.Accessible', 'Name');
  return defined $v ? "$v" : '';
}

sub a11y_states {
  my ($dest, $path) = @_;
  my $r = a11y_call($dest, $path, 'org.a11y.atspi.Accessible', 'GetState', '');
  return () unless $r;
  my @v = unmarshal_full($r->[0], $r->[1]);
  return () unless @v && ref($v[0]) eq 'ARRAY';
  return @{ $v[0] };
}

sub dbus_call_any_bus {
  my ($sock, $dest, $path, $iface, $member, $sig, @args) = @_;
  return msg_call($sock, $dest, $path, $iface, $member, $sig || '', @args);
}

# ----------------------------------------------------------------------------
# Hyprland focus
# ----------------------------------------------------------------------------

sub hyprctl_activewindow {
  my $out = `hyprctl activewindow -j 2>/dev/null`;
  return undef unless defined $out && length $out;
  my %f;
  if    ($out =~ /"class":\s*"([^"]*)"/)        { $f{class} = $1 }
  if    ($out =~ /"initialClass":\s*"([^"]*)"/) { $f{initialClass} = $1 }
  if    ($out =~ /"title":\s*"([^"]*)"/)         { $f{title} = $1 }
  if    ($out =~ /"pid":\s*(\d+)/)               { $f{pid} = $1 }
  return \%f;
}

# ----------------------------------------------------------------------------
# menu extraction
# ----------------------------------------------------------------------------

sub build_menu {
  my ($dest, $path, $depth, $nodes, $deadline) = @_;
  return [] if $depth > $MAX_DEPTH || now() >= $deadline || $$nodes >= $MAX_NODES;

  my @out;
  for my $child (a11y_children($dest, $path)) {
    last if $$nodes >= $MAX_NODES || now() >= $deadline;
    my ($cd, $cp) = @$child;
    $$nodes += 1;

    my $role = a11y_role_name($cd, $cp);

    if ($role eq 'separator') { push @out, { sep => 1 }; next }

    my $kind = $role eq 'menu item'            ? 'item'
             : $role eq 'check menu item'      ? 'checkbox'
             : $role eq 'radio menu item'      ? 'radio'
             : $role eq 'menu'                 ? 'item'     # bare submenu node
             : '';
    next unless $kind;

    my %item;
    $item{label} = a11y_name($cd, $cp);
    $item{bus}  = $cd;
    $item{path} = $cp;

    my @states = a11y_states($cd, $cp);
    my %st;
    for my $mask (@states) { for (my $b = 0; $b < 32; $b++) { $st{$b} = 1 if $mask & (1 << $b) } }
    # AtspiStateType (0-based bit positions): ENABLED=8, SENSITIVE=24, CHECKED=4.
    # GTK/Qt set ENABLED; LibreOffice toggles SENSITIVE only.
    $item{enabled} = $st{8} || $st{24} ? 1 : 0;
    $item{checked} = $st{4} ? 1 : 0;

    # submenu children (role 'menu' / 'popup menu')
    my @sub;
    for my $k (a11y_children($cd, $cp)) {
      my $krole = a11y_role_name($k->[0], $k->[1]);
      next unless $krole eq 'menu' || $krole eq 'popup menu';
      push @sub, @{ build_menu($k->[0], $k->[1], $depth + 1, $nodes, $deadline) };
    }
    if (@sub) { $item{submenu} = \@sub }
    push @out, \%item;
  }
  return \@out;
}

sub find_menubar {
  my ($dest, $path, $nodes) = @_;
  my $deadline = now() + $WALK_TIMEOUT;
  my %seen;
  my @stack = ([$dest, $path, 0]);
  while (@stack) {
    my ($d, $p, $depth) = @{ pop @stack };
    my $key = "$d\0$p";
    next if $seen{$key}++;
    next if $depth > $MAX_DEPTH || $$nodes >= $MAX_NODES || now() >= $deadline;
    $$nodes += 1;
    my $role = a11y_role_name($d, $p);
    return [$d, $p] if $role eq 'menubar' || $role eq 'menu bar';
    next if $depth >= $MAX_DEPTH;
    for my $child (a11y_children($d, $p)) {
      push @stack, [$child->[0], $child->[1], $depth + 1];
    }
  }
  return undef;
}

# ----------------------------------------------------------------------------
# JSON output
# ----------------------------------------------------------------------------

sub enc_bool { return $_[0] ? 'true' : 'false' }

sub enc_item {
  my ($it, $depth) = @_;
  return 'null' if $depth > 8;
  if ($it->{sep}) { return '{"sep":true}' }
  my $j = '{"label":' . json_str($it->{label});
  $j .= ',"bus":' . json_str($it->{bus});
  $j .= ',"path":' . json_str($it->{path});
  $j .= ',"enabled":' . enc_bool($it->{enabled});
  if ($it->{checked}) { $j .= ',"checked":true' }
  if ($it->{submenu}) {
    $j .= ',"kind":"submenu","children":[' . join(',', map { enc_item($_, $depth + 1) } @{ $it->{submenu} }) . ']';
  }
  return $j . '}';
}

sub enc_menus { return join(',', map { enc_item($_, 0) } @{ $_[0] }) }

sub write_active {
  my ($focus, $dep) = @_;   # $dep = {name, menus} or undef
  my $app = 'null';
  if ($focus) {
    $app = '{"class":' . json_str($focus->{class} // '')
         . ',"initialClass":' . json_str($focus->{initialClass} // '')
         . ',"title":' . json_str($focus->{title} // '')
         . ',"name":' . json_str(($dep && $dep->{name}) || '') . '}';
  }
  my $menus = '[]';
  $menus = '[' . enc_menus($dep->{menus}) . ']' if $dep && $dep->{menus};
  my $json = '{"app":' . $app . ',"menus":' . $menus . '}';
  my $tmp = "$ACTIVE_FILE.tmp";
  open my $fh, '>', $tmp or return;
  print {$fh} $json;
  close $fh;
  rename $tmp, $ACTIVE_FILE;
  chmod 0600, $ACTIVE_FILE;
}

# ----------------------------------------------------------------------------
# activation
# ----------------------------------------------------------------------------

sub do_action {
  my ($bus, $path) = @_;
  return unless defined $bus && length $bus && defined $path && length $path;
  # Modern at-spi2 Action interface: DoAction(i) -> b.  (GetNActions was the
  # at-spi1 method; current toolkits expose the NActions property instead.)
  my $d = a11y_call($bus, $path, 'org.a11y.atspi.Action', 'DoAction', 'i', 0);
  debug "DoAction on $path: " . (($d && @{$d}) ? 'ok' : 'failed');
}

# ----------------------------------------------------------------------------
# scan lifecycle
# ----------------------------------------------------------------------------

sub ensure_buses {
  unless ($session_sock) {
    my $addr = $ENV{DBUS_SESSION_BUS_ADDRESS} || "unix:path=$ENV{XDG_RUNTIME_DIR}/bus";
    $session_sock = bus_connect($addr);
    debug "session bus: $addr";
    # dbus-broker enforces the spec: every message after BEGIN must be Hello().
    # Without it the broker disconnects us ("sent a message before calling
    # Hello()") and the whole scan wedges.
    my $h = msg_call($session_sock, 'org.freedesktop.DBus', '/org/freedesktop/DBus',
                     'org.freedesktop.DBus', 'Hello', '');
    die "session bus Hello failed\n" unless $h;
  }
  unless ($a11y_sock) {
    my $addr;
    my $r = msg_call($session_sock, 'org.a11y.Bus', '/org/a11y/bus', 'org.a11y.Bus', 'GetAddress');
    if ($r) {
      my @v = unmarshal_full($r->[0], $r->[1]);
      $addr = $v[0];
    }
    unless (defined $addr && length $addr) {
      my $bp = "$ENV{XDG_RUNTIME_DIR}/at-spi/bus";
      if (-r $bp) {
        open(my $fh, '<', $bp) or die "cannot read $bp";
        chomp($addr = do { local $/; <$fh> });
        close $fh;
      }
    }
    unless (defined $addr && length $addr) {
      my $bp = "$ENV{XDG_RUNTIME_DIR}/at-spi/bus_0";
      $addr = "unix:path=$bp" if -S $bp;
    }
    return 0 unless defined $addr && length $addr;
    $a11y_sock = bus_connect($addr);
    msg_call($a11y_sock, 'org.freedesktop.DBus', '/org/freedesktop/DBus',
             'org.freedesktop.DBus', 'Hello', '');
    debug "a11y bus: $addr";
  }
  return 1;
}

sub scan {
  my ($focus) = @_;
  ensure_buses() or return;

  my %wanted;
    my $class = lc($focus->{class} // '');
    my $init  = lc($focus->{initialClass} // '');
    $wanted{lc($_)} = 1 for ($class, $init);
    # LibreOffice exposes its a11y root as "soffice" regardless of writer/calc/...
    $wanted{lc('soffice')} = 1 if $class =~ m{^libreoffice-} || $init =~ m{^libreoffice-};

  my $nodes = 0;

  my $pref;
  for my $app (a11y_children('org.a11y.atspi.Registry', '/org/a11y/atspi/accessible/root')) {
    my ($ab, $ap) = @$app;
    my $an = lc(a11y_name($ab, $ap));
    next if $an eq 'quickshell';
    next unless length $an;
    for my $w (keys %wanted) {
      next unless length $w;
      if ($an eq $w || index($an, $w) != -1 || index($w, $an) != -1) { $pref = [$ab, $ap]; last }
    }
    last if $pref;
  }

  if (!$pref) {
    # No AT-SPI peer for the focused window (e.g. a plain terminal). Report the
    # window truthfully so the bar shows the app title -- never fall back to
    # some random registry service (previously: xdg-desktop-portal-gtk).
    write_active($focus, { name => ($focus->{title} || $focus->{class} || ''), menus => [] });
    debug "no accessible app for " . ($focus->{class} // '') . " -> title only";
    return;
  }

  my $app = $pref;

  my $app_name = a11y_name($app->[0], $app->[1]);
  my $bar = find_menubar($app->[0], $app->[1], \$nodes);

  if ($bar) {
    my $menus = build_menu($bar->[0], $bar->[1], 0, \$nodes, now() + $WALK_TIMEOUT);
    write_active($focus, { name => $app_name, menus => $menus });
    debug "menus: " . scalar(@$menus) . " top-level for $app_name";
  } else {
    write_active($focus, { name => $app_name, menus => [] });
    debug "no menubar for $app_name";
  }
}

# ----------------------------------------------------------------------------
# main
# ----------------------------------------------------------------------------

sub main {
  mkdir $STATE_DIR, 0700 unless -d $STATE_DIR;
  # Single-instance guard: the systemd unit and the widget's self-start
  # fallback may both try to run a bridge. The first one to grab the lock owns
  # the state dir; any other copy exits immediately.
  my $lock_fh;
  open $lock_fh, '>>', "$STATE_DIR/bridge.lock" or die "lock: $!";
  flock($lock_fh, LOCK_EX | LOCK_NB) or exit 0;
  system('mkfifo', '-m', '0600', $ACTIVATE_FIFO) unless -p $ACTIVATE_FIFO;
  sysopen my $fifo, $ACTIVATE_FIFO, O_RDWR | O_NONBLOCK or die "fifo: $!";

  my $last_scan = 0;
  my $last_key = '';
  debug "bridge started -> $STATE_DIR";

  while (1) {
    my $focus = hyprctl_activewindow();
    my $key = $focus ? ($focus->{class} // '') . '|' . ($focus->{pid} // '') : '';

    if ($focus && (now() - $last_scan >= $SCAN_INTERVAL || $key ne $last_key)) {
      my $ok = eval { scan($focus); 1 };
      debug "scan error: $@" if !$ok && defined $@ && length $@;
      $last_scan = now();
      $last_key = $key;
    } elsif (!$focus && now() - $last_scan >= $SCAN_INTERVAL) {
      write_active(undef, undef);
      $last_scan = now();
    }

    while (1) {
      my $line = <$fifo>;
      last unless defined $line;
      chomp $line;
      next unless length $line;
      my ($bus, $path) = split /\0/, $line, 2;
      debug "activate: $bus $path";
      eval { do_action($bus, $path) };
      debug "activate error: $@" if $@ && length $@;
    }

    select(undef, undef, undef, $FOCUS_INTERVAL);
  }
}

$SIG{TERM} = sub { exit 0 };
main() unless $ENV{BRIDGE_NO_MAIN};