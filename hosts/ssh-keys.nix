# Public SSH keys for every machine, kept in ssh-keys.json so osadmit and
# osrevoke (on stratus) can edit them. Public keys aren't secret; private keys
# never leave their machine.
#
# hosts: host keys (/etc/ssh/ssh_host_ed25519_key.pub). Every machine trusts
#   these, so the first `ssh <host>` never asks "are you sure?".
# users: user keys (~/.ssh/id_ed25519.pub) allowed to log in to stratus and
#   fractus. mackerel (work) is here, admitted with --outbound-only: it may
#   log in to the others, but nothing logs in to it.
#
# Add a machine: `osadmit <host>`. Remove one: `osrevoke <host>`.
builtins.fromJSON (builtins.readFile ./ssh-keys.json)
