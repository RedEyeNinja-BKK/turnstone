# self-API bridge test harness

Three independent suites. The subjects under test are `../server.py` (the MCP
bridge), `../deploy/deploy-self-mcp.sh` (the deploy verifier) and
`../../../scripts/siwc_direct_oauth_probe.py`, so all three must be present for
the suite to run.

## Running them

Two of the suites are pure stdlib and run under any Python 3.13:

```bash
python3 -m unittest discover -s integrations/turnstone-self-api/tests -p 'test_bridge*.py' -v
bash integrations/turnstone-self-api/tests/test_deploy_verifier.sh
```

The third imports `jwt`, `cryptography` and `pytest`, so it needs an interpreter
that has them:

```bash
/var/lib/turnstone/github/siwc-venv/bin/python -m pytest \
    integrations/turnstone-self-api/tests/test_siwc_direct_oauth.py -q
```

`test_bridge.py`'s docstring suggests a bare `unittest discover` over the whole
directory. That does not work: discovery imports `test_siwc_direct_oauth.py`,
which raises `ModuleNotFoundError: No module named 'jwt'` on the interpreter
that runs the other suites, and the run reports `FAILED (errors=1)`. Use the
`-p 'test_bridge*.py'` filter above. Do not resolve it by installing `jwt` into
the system interpreter.

Set `TMPDIR=/var/tmp` on this host — `/tmp` is a small tmpfs and a pytest run
fills it.

## Expected results

| Suite | Result |
| --- | --- |
| `test_bridge*.py` (unittest) | 45 passed |
| `test_deploy_verifier.sh` | `passed=14 failed=0` |
| `test_siwc_direct_oauth.py` (pytest) | 70 passed |

The deploy-verifier suite extracts its subject block from
`deploy-self-mcp.sh` by marker and runs it verbatim, so it cannot drift from
what actually deploys. Passing it against a different copy of the deploy script
requires `bash tests/test_deploy_verifier.sh <path/to/deploy-self-mcp.sh>`.

`test_bridge_patch.py` honours `SELF_MCP_SERVER=/path/to/server.py`, which is
how each patch test is proven to fail against the pre-patch bridge.

## Not offline

`test_model_inference.py` is a live harness, not a unit test: it loads the
production registry and issues a real completion. It is excluded from the
`test_bridge*` filter by name and is run explicitly:

```bash
env -u TURNSTONE_SENSOR_ENABLED TURNSTONE_CONFIG=/etc/turnstone/config.toml \
    PYTHONPATH=/opt/turnstone-overlays/openai-oauth-v187-r2 \
    /opt/turnstone-venv/bin/python \
    integrations/turnstone-self-api/tests/test_model_inference.py ALIAS [ALIAS ...]
```

`mcp_acceptance_client.py` is likewise a live client: it drives the deployed
bridge through its sudoers-authorized launcher and needs that launcher, not the
files here.
