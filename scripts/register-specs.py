#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Writes the two first-deploy files from the template (README, "First deploy, in two steps").

  register-specs.py spec/quipman.template.json spec/quipman.register.json spec/quipman.update.json

The register spec leaves out every secret, plus GIT_REPO_URL (Orbit would save a clone URL with
no working token in /app/config.json) and ALLOW_EMPTY_RESTORE (postgres would initialise with no
password it can keep). The update file is the `changes` argument of flux_update_private_app.
"""
import copy
import json
import sys

# The web image changed after the first deploy: nginx 1.30.7, the login and log shipping.
COMMITS = {"web": "71e9dbb", "db": "d515a8e", "bak": "d515a8e"}
DIGESTS = {
    "web": "sha256:f2b6c81b6e9c79aa39275814ba2ccb1c3b002775a1c68b0f1a0e50c097fa9b82",
    "db": "sha256:17edf80c732a073ff20558db0b545d870c0e11ca10695d3a8a1e91738699f31a",
    "bak": "sha256:a74fafcae96f153f0c38f2ddc399f1e1179cf5376bb2babfeeb1fcacddc9f566",
}
WEB_PORT = 37813
USER_AGENT = "travelling-quipman/1.0 (contact: ops@quip.network)"
STAGED = {
    "api": ["GIT_TOKEN", "QUIPMAN_DATABASE_URL", "QUIPMAN_RESULTS_S3", "QUIPMAN_ROADS_S3",
            "QUIPMAN_BACKUP_PASSPHRASE", "ONEUPTIME_TELEMETRY_KEY"],
    "web": ["QUIPMAN_WEB_LOGIN", "ONEUPTIME_TELEMETRY_KEY"],
    "db": ["POSTGRES_PASSWORD", "QUIPMAN_DB_S3", "QUIPMAN_BACKUP_PASSPHRASE"],
    "bak": ["QUIPMAN_DATABASE_URL", "QUIPMAN_DB_S3", "QUIPMAN_RESULTS_S3",
            "QUIPMAN_BACKUP_PASSPHRASE", "QUIPMAN_HEARTBEAT_URL"],
}
# Staged too when the value exists; the API runs without it (no D-Wave).
OPTIONAL_STAGED = {"api": ["DWAVE_API_TOKEN"]}
SET_IN_UPDATE = {"api": "GIT_REPO_URL", "db": "ALLOW_EMPTY_RESTORE"}


def main(tpl_path: str, reg_path: str, upd_path: str) -> None:
    with open(tpl_path) as f:
        reg = copy.deepcopy(json.load(f))
    changes = []
    for c in reg["compose"]:
        n = c["name"]
        if n in DIGESTS:
            c["repotag"] = c["repotag"].replace("<commit>", COMMITS[n]) + "@" + DIGESTS[n]
        if c["ports"]:
            c["ports"] = [WEB_PORT]
        drop = set(STAGED.get(n, []) + OPTIONAL_STAGED.get(n, []))
        env, later = [], {}
        for entry in c["environmentParameters"]:
            key, value = entry.split("=", 1)
            if key in drop:
                continue
            if key == SET_IN_UPDATE.get(n):
                later[key] = value
                continue
            if key == "QUIPMAN_USER_AGENT":
                entry = f"QUIPMAN_USER_AGENT={USER_AGENT}"
            if "<" in entry:
                sys.exit(f"{n}: {key} still has a placeholder and is not staged")
            env.append(entry)
        c["environmentParameters"] = env
        change = {"component": n}
        if later:
            change["set_env"] = later
        if STAGED.get(n):
            change["set_env_from_staged"] = STAGED[n]
        if len(change) > 1:
            changes.append(change)
        total = len(env) + len(later) + len(drop)
        print(f"{n}: {len(env)} env at registration, {total} after the update (Flux allows 20)",
              file=sys.stderr)
        if total > 20:
            sys.exit(f"{n}: more than 20 env vars")
    if "<" in json.dumps(reg):
        sys.exit("the register spec still holds a placeholder")
    with open(reg_path, "w") as f:
        json.dump(reg, f, indent=2)
        f.write("\n")
    with open(upd_path, "w") as f:
        json.dump({"name": reg["name"], "changes": changes, "optional_staged": OPTIONAL_STAGED},
                  f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    main(*sys.argv[1:4])
