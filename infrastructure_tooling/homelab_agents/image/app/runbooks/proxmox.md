# Proxmox guest destroyed

Source: `index=infra sourcetype=linux:journald host=proxmox*`, pvedaemon task lines (`<user> starting task UPID:...:qmdestroy:<vmid>:...`).

Known: Packer (`root@pam!packer`, the GitHub workflow that rebuilds templates every Monday at 12:00 UTC) deletes its own templates 9000-9006 and is not reported. The terraform-apply workflow uses the same Proxmox token as Packer, so a VM Terraform replaces (a change to `proxmox/terraform/main.tf`) shows up as that token on a VM id outside 9000-9006. The owner removes test VMs by hand.

Check: who (`user`, a person `user@realm` or a token `user@realm!token`), which guest (`object`), and the matching `end task` line (`OK` or an error). Was it a template or a VM that runs something (Terraform's `main.tf` lists the VMs; a host that stopped sending telemetry at the same time was running)? For the Packer token on another id, look for a terraform-apply run at the same time and a commit to `main.tf` that explains it. For a person, look for their Proxmox login (pvedaemon/pveproxy) and from where. Destruction by an unknown token, or of several guests in a row, is an incident.

# Proxmox user, token or permission changed

Source: `index=audit sourcetype=pve:access` (`user`, `src`, `method`, `uri`, `status`), one event per write to the Proxmox API, from pveproxy's access log on the node that served it. `object` is the method and path: `POST /access/users/<user>/token/<name>` creates a token, `PUT /access/acl` changes permissions, `DELETE` removes. The log has no request body, so it doesn't say which role or password was set. A web UI request (`/api2/extjs/`) can show status 200 for a change Proxmox refused.

These changes are rare: any finding needs an explanation. Known users are the owner (a person `user@realm`, from the owner's own computer) and automation tokens (`user@realm!token`), which build templates and VMs and have no reason to touch `/access`.

Check:
- The login behind it: `index=infra sourcetype=linux:journald host=proxmox* "successful auth"` for that user in the two hours before, and any failed logins from the same address.
- What else that user and address did: `index=audit sourcetype=pve:access user="<user>" src="<src>" earliest=-24h | table _time host method uri status`. A new token or user followed by guest changes, a console session or a backup download is an account takeover pattern.
- Whether it was undone (a later DELETE on the same path).

A change by a token, from an unknown address, or after failed logins is an incident. The owner can list the current state on a node with `pveum user list`, `pveum user token list <user>` and `pveum acl list`; recommend that when the log can't say what was changed.
