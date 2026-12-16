use strict;
use warnings;
use Getopt::Long;

GetOptions('help' => sub { print "usage\n" });
my ($first, $second) = ($ARGV[0], $ARGV[1]);
print "$first $second\n";
