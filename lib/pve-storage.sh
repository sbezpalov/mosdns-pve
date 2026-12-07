# shellcheck shell=bash
# Проверка выбранного хранилища теми же функциями, что использует pvesm status.
pve_storage_active() {
  perl -MPVE::Storage -e '
    use strict;
    use warnings;
    my ($storage, $content) = @ARGV;
    PVE::RPCEnvironment->setup_default_cli_env();
    my $cfg = PVE::Storage::config();
    my $scfg = PVE::Storage::storage_check_enabled($cfg, $storage);
    my $types = $scfg->{content};
    my %specific = (images => "vm-vol", rootdir => "ct-vol");
    my $volume_type = $specific{$content};
    exit 1 unless $types->{$content} || ($volume_type && $types->{$volume_type});

    my $cache = { status_only => 1 };
    PVE::Storage::activate_storage($cfg, $storage, $cache);
    my $plugin = PVE::Storage::Plugin->lookup($scfg->{type});
    my (undef, undef, undef, $active) = $plugin->status($storage, $scfg, $cache);
    exit($active ? 0 : 1);
  ' -- "$1" "$2" >/dev/null
}
