# GitHub main branch changed outside a pull request

Source: `index=audit sourcetype=github:activity` (`repo`, `activity_type`, `ref`, `before`, `after`, `user`), GitHub's repository activity, pulled every 10 minutes, so findings arrive 25 to 40 minutes after the push. A merged pull request is `activity_type=pr_merge` and never reported; a finding is a `push`, `force_push`, `branch_deletion` or `branch_creation` on main.

The homelab repository deploys itself: Argo CD applies main to the cluster within minutes, and pushes to main can start GitHub Actions on runners inside the homelab. All changes there go through pull requests, so a direct push is not routine.

Check:
- Who, and what else they did: `index=audit sourcetype=github:activity user="<user>" earliest=-24h | table _time repo activity_type ref before after`.
- What changed: read the compare link in `detail` if you can; otherwise give it to the owner. A force push can also remove commits: `before` is what main pointed to.
- What it deployed: Argo CD syncs and new or changed workloads after the push (`index=audit sourcetype=kube:apiserver:audit`), and runner jobs.

An unknown user, a force push, or a change to workflows, RBAC, secrets or images nobody announced is an incident: recommend reverting main to `before`, then reviewing the account's sessions, tokens and keys. A push by the owner that they can explain is expected_activity, but say that the branch rule was bypassed or is off.
