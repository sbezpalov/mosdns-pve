package PVE::Cluster;

use strict;
use warnings;

my $updated;
sub PVE::INotify::nodename { return "pve1" }

sub cfs_update {
    my ($fail) = @_;
    die "expected strict CFS refresh\n" unless $fail;
    die "mock pmxcfs connection refused\n" if ($ENV{MOCK_GUEST_INVENTORY} // "") eq "error";
    $updated = 1;
}

sub get_vmlist {
    die "guest inventory was not refreshed\n" unless $updated;
    my $case = $ENV{MOCK_GUEST_INVENTORY} // "empty";
    my $vmid = $ENV{MOCK_GUEST_VMID} // 153;
    return { version => 0 } if $case eq "empty";
    return {} if $case eq "invalid";
    return { version => 1, ids => [] } if $case eq "bad-ids";

    my %records = (
        ct          => { node => "pve1", type => "lxc" },
        vm          => { node => "pve1", type => "qemu" },
        remote      => { node => "pve2", type => "qemu" },
        remote_ct   => { node => "pve2", type => "lxc" },
        "bad-entry" => { type => "qemu" },
    );
    my $guest = $records{$case} or die "unexpected test inventory '$case'\n";
    return { version => 1, ids => { $vmid => $guest } };
}

1;
