environment         = "production"
instance_type       = "t3.small" # headroom over staging; still a single host (see README for the HA design)
root_volume_size_gb = 20
log_retention_days  = 30 # long enough to investigate an incident reported late
