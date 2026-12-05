# Public SSH keys for every machine. Public keys aren't secret, so they live
# here in the open; private keys never leave their machine.
{
  # Host keys (/etc/ssh/ssh_host_ed25519_key.pub). Every machine trusts these,
  # so the first `ssh <host>` never asks "are you sure?".
  hosts = {
    stratus = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBmqr5bVYYlWviKDznNaw5ncyjFfigQ5VtOky032+ydm";
  };

  # User keys (~/.ssh/id_ed25519.pub) allowed to log in to stratus and fractus.
  # To revoke a machine (lost, stolen, sent for repair), delete its line and
  # run osupgrade on stratus and fractus. mackerel (work) may log in to the
  # others, but nothing logs in to mackerel.
  users = {
    stratus = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDCEvBHtMr+TfK/5LJ8gTDKAFwYPjjd5u+FYOokfSqG8 resonatortune@stratus";
  };
}
