#!/usr/bin/perl
# task_fa00 recorder redactor (stdin -> stdout). Keeps loopback, Docker embedded DNS and the four public resolvers the
# task configures; masks every other IPv4, every IPv6, MAC addresses, the home dir, user and host names.
# Env: RED_USER RED_HOSTS (space separated) RED_HOME RED_TT (throwaway topic) RED_PATHS (space separated prefixes)
use strict; use warnings;
my %keep = map { $_ => 1 } qw(9.9.9.9 149.112.112.112 1.1.1.1 1.0.0.1 0.0.0.0 127.0.0.1 127.0.0.11 127.0.0.53 127.0.0.54);
my @hosts = grep { length } split ' ', ($ENV{RED_HOSTS} // '');
my @paths = grep { length } split ' ', ($ENV{RED_PATHS} // '');
my $user = $ENV{RED_USER} // ''; my $home = $ENV{RED_HOME} // ''; my $tt = $ENV{RED_TT} // '';
while (my $l = <STDIN>) {
  $l =~ s/\Q$home\E/~/g if length $home;
  $l =~ s/\Q$tt\E/<throwaway-topic>/g if length $tt;
  for my $h (@hosts) { $l =~ s/\b\Q$h\E\b/<host>/g; }
  $l =~ s/\b\Q$user\E\b/<user>/g if length $user;
  for my $p (@paths) { $l =~ s/\Q$p\E\S*/<redacted-path>/g; }
  $l =~ s/\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b/<redacted-mac>/g;
  # IPv6: contains '::' with a hex group, or has >= 3 colons between hex groups (timestamps have at most 2)
  $l =~ s/(?<![\w:])(?=[0-9a-fA-F:]*[0-9a-fA-F])(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(?![\w:])/
         my $m = $&; $m eq '::1' ? $m : (($m =~ tr|:|:|) >= 3 || $m =~ m|::|) ? '<redacted-ipv6>' : $m/ge;
  $l =~ s/\b(\d{1,3}(?:\.\d{1,3}){3})\b/$keep{$1} ? $1 : '<redacted-ip>'/ge;
  print $l;
}
