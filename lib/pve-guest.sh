# shellcheck shell=sh
# Читаем список гостей pmxcfs. Ошибка доступа к кластеру не означает свободный ID.
pve_guest_state() {
  perl -MPVE::Cluster -e '
    use strict;
    use warnings;
    my ($vmid) = @ARGV;
    PVE::Cluster::cfs_update(1);
    my $list = PVE::Cluster::get_vmlist();
    die "invalid guest list from pmxcfs\n"
        unless ref($list) eq "HASH" && ($list->{version} // "") =~ /\A[0-9]+\z/;
    # На пустом узле pmxcfs возвращает версию без поля ids.
    my $ids = exists($list->{ids}) ? $list->{ids} : {};
    die "invalid guest IDs from pmxcfs\n" unless ref($ids) eq "HASH";
    if (!exists($ids->{$vmid})) {
        print "absent\n";
        exit 0;
    }
    my $guest = $ids->{$vmid};
    die "invalid guest record for ID $vmid\n"
        unless ref($guest) eq "HASH" && ($guest->{node} // "") =~ /\A[A-Za-z0-9_.-]+\z/
            && ($guest->{type} // "") =~ /\A(?:qemu|lxc|openvz)\z/;
    if ($guest->{node} ne PVE::INotify::nodename()) {
        print "remote:$guest->{node}\n";
    } else {
        print $guest->{type} eq "qemu" ? "vm\n" : "ct\n";
    }
  ' -- "$1" || {
    printf 'ОШИБКА: не удалось проверить идентификатор %s в реестре гостей PVE.\n' "$1" >&2
    return 1
  }
}

pve_require_free_guest() (
  pve_preflight_state=$(pve_guest_state "$1") || exit 1
  case "$pve_preflight_state" in
    absent) exit 0 ;;
    remote:*) printf 'ОШИБКА: идентификатор %s уже занят на узле %s.\n' "$1" "${pve_preflight_state#remote:}" >&2 ;;
    *) printf 'ОШИБКА: идентификатор %s уже занят.\n' "$1" >&2 ;;
  esac
  exit 1
)
