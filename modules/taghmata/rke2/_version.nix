# The RKE2 minor every taghmata node runs (pkgs.rke2_<minor>), and the one the
# etcd restore drill restores with: a snapshot must be read back by the same
# RKE2 it was taken with. One minor per step, control plane first, node by node
# (HOM-224, docs/manual.md). nixidy's API check follows it two minors ahead.
"1_36"
