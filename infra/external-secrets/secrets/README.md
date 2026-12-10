# ExternalSecrets for namespaces deployed from other repos

belay, minutes, trailwave-dev/-prod, utensil-maker, stoat, dev-registry and
opengovlangford are deployed from elsewhere, but their Secrets live in
OpenBao like everything else (`homelab/<namespace>/<secret-name>`). The
`ExternalSecret`s that sync them are kept here, one folder per namespace.
