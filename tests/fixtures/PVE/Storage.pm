package PVE::Storage;

use strict;
use warnings;

my $cli_ready = 0;
sub PVE::RPCEnvironment::setup_default_cli_env { $cli_ready = 1 }

sub config {
    die "PVE CLI environment was not initialized\n" unless $cli_ready;
    return {
        ids => {
            local              => { type => "dir",     content => { snippets => 1, vztmpl => 1 } },
            "local-lvm"        => { type => "lvmthin", content => { images => 1 } },
            "vm-only"          => { type => "dir",     content => { images => 1 } },
            "ct-only"          => { type => "dir",     content => { rootdir => 1 } },
            "vm-volume-only"   => { type => "dir",     content => { "vm-vol" => 1 } },
            "ct-volume-only"   => { type => "dir",     content => { "ct-vol" => 1 } },
            "vm-state-only"    => { type => "dir",     content => { "vm-state" => 1 } },
            "remote-only"      => { type => "dir",     content => { images => 1 }, remote => 1 },
            "offline"          => { type => "dir",     content => { images => 1 }, inactive => 1 },
            "unreachable"      => { type => "dir",     content => { images => 1 }, no_connection => 1 },
        },
    };
}

sub storage_check_enabled {
    my ($cfg, $storage) = @_;
    my $scfg = $cfg->{ids}->{$storage} or die "unknown storage '$storage'\n";
    die "storage '$storage' is not available on this node\n" if $scfg->{remote};
    return $scfg;
}

sub activate_storage {
    my ($cfg, $storage, $cache) = @_;
    my $scfg = storage_check_enabled($cfg, $storage);
    die "storage '$storage' is not online\n" if $scfg->{no_connection};
    $cache->{activated}->{$storage} = 1;
}

package PVE::Storage::Plugin;

sub lookup {
    my ($class) = @_;
    return $class;
}

sub status {
    my ($class, $storage, $scfg, $cache) = @_;
    die "storage '$storage' was not activated\n" unless $cache->{activated}->{$storage};
    return (1024, 1024, 0, !$scfg->{inactive});
}

1;
