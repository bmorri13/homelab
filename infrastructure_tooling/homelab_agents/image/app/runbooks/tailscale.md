# Tailscale access policy, keys and devices

Source: Tailscale's configuration audit log, `index=audit sourcetype=tailscale:audit` (`ts_action`, `origin`, `user`, `object_category`, `object`, `target.property`, `old`, `new`, `eventGroupID`), pulled every 10 minutes, so findings arrive 25 to 40 minutes after the change. `origin` is where it was made: ADMIN_CONSOLE, NODE (a device logging in or changing itself), CONTROL (Tailscale's own expiry) or an API. The log has no source address.

One owner runs the tailnet, and every homelab host is reached through it. Occasional changes by the owner in the admin console are normal, often several together: a key created, a device joining with it, then the key used up (REVOKE from NODE).

Check, for every finding:
- What else happened around it: `index=audit sourcetype=tailscale:audit earliest=-24h | table _time ts_action origin user object_category object target.property`. Events with the same `eventGroupID` are one action.
- What was reached afterwards: Tailscale SSH logins from the device or user (`index=infra "SSH login"`).

By detection:
- *Access policy, user or setting changed*: for an ACL change, compare `old` and `new` and say which rule changed: who gained access to what, new SSH rules, or a wildcard. Don't quote the whole policy. A new user, a role raised, or access opened wider by anyone but the owner is an incident.
- *Key or API credential created*: does the description match something the owner is setting up? A reusable auth key that never expires, or an API credential with write scope, deserves a mention even when expected. An unexplained one should be revoked.
- *Device added or given a tag*: is it a known homelab host or one of the owner's computers? A new VM joins when it is built. An unknown device, or a tag that gives a device more reach than its role needs, should be removed in the admin console.
