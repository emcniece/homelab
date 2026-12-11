# ExternalSecrets for namespaces deployed from other repos

belay, trailwave-dev/-prod, utensil-maker, stoat, dev-registry and
opengovlangford are deployed from elsewhere, but their Secrets live in
OpenBao like everything else (`homelab/<namespace>/<secret-name>`). The
`ExternalSecret`s that sync them are kept here, one folder per namespace.

minutes is the exception: its Secrets are still in OpenBao (`homelab/minutes/...`), but its
`ExternalSecret`s moved to its own repo with the rest of its deployment on 2026-12-11
(github.com/LangfordOGSociety/minutes, `deploy/homelab/externalsecrets.yaml`; `argocd/apps/minutes.yaml`).
