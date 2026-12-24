# Kubernetes workload health (not available, restarting, stuck pods)

Check the Argo CD application that owns the namespace (resource tree, events, workload logs), Kubernetes events in `index=k8s` for the namespace (FailedScheduling, BackOff, OOMKilled, image pull errors), and the pod's own logs just before restarts. Note when it started and whether it lines up with a sync or an image update (Renovate merges bump images often). Single-node k3s: resource pressure on k3s-01 (memory, disk) affects everything at once.

A Failed pod that belongs to a Job or CronJob is the record of one run that failed (CronJobs keep their last few failed Jobs), not a pod that is stuck. Compare it with the runs since: the application's resource tree, or `k8s.pod.phase` by pod name for the namespace over the last three days (3 is Succeeded, 4 is Failed). If later runs succeeded it is transient; say how many runs failed out of how many. Read the failed pod's logs in `index=k8s` for the cause.
