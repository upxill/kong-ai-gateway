# Applying changes

[Back to the README](../README.md)

Changes to `terraform/`, `settings.yaml`, `apps/`, `models/`, `mcp/` and `a2a/` go through GitHub. The only secret it needs is `KONNECT_TOKEN`.

1. Make the change on a branch and open a pull request.
2. **Checks** validates the files, looks for leaked keys, and shows the plan of each region on the run's summary page.
3. Review the plan. Merge only when all three checks have passed: one for the files, and one plan per region.
4. **Plan:** start **Actions > Deploy to Konnect > Run workflow** and choose a region. It opens an issue with
   the plan, assigned to whoever started it. Nothing changes in Konnect yet.

   | Region | What it plans |
   |---|---|
   | `east` | East only. After applying, test it with `bash tests/test.sh "Say hello" groq east`. |
   | `west` | West only. Do this once east is fine. |
   | `both` | Both in one plan. When applied, west starts only if east succeeded. |

5. **Decide:** read the plan in the issue and answer with one of these comments:

   | Comment | What happens |
   |---|---|
   | `approve east`, `approve west` or `approve both` | Checks everything again, applies exactly that plan, commits the new state to `main`, and closes the issue |
   | `approve east deletes` | The same, for a plan that deletes or replaces something. Use the region of the plan. |
   | `reject` | Closes the issue and changes nothing |

   The result is written in the issue, so it keeps a record of who decided what. Other comments are ignored,
   so the plan can be discussed there. The region must be the one in the issue.

6. Run `git pull` before the next change, to get the new state.

The same from the terminal:

```bash
gh workflow run deploy.yml -f region=east          # or west, or both
gh run watch
gh issue list --label konnect-plan
gh issue view ISSUE_NUMBER
gh issue comment ISSUE_NUMBER --body "approve east"
gh run watch
git pull
```

A plan expires after 3 days. If a check or deployment fails, `gh run view --log-failed | tail -40` shows the error.

Until west is deployed too, the regions differ, and the load balancer can send a caller to either one.
Pull requests show what is still waiting for each region.

Before asking, the pipeline checks the plan and shows the result in the issue. If a check fails, the plan cannot
be approved. Pull requests run the same checks, except the last one:

| Check | Protects against |
|---|---|
| Every model requires an Entra ID login, and all but the default name the apps that may use them | A model that anyone can use |
| Every model has a limit of 4,096 tokens or less per answer | Unexpected cost |
| Every model limits the tokens a minute of each app, counted for both regions together | One app using up a model for everyone |
| Every question to a model is checked for secrets, card numbers and known attacks | A key or card number sent to a provider |
| Emails and phone numbers are hidden from every model, and never logged | Personal data sent to a provider |
| Every model gets the company rules | A model that invents sources, or changes placeholders |
| Logs hold no questions, answers, keys or addresses of people | Private data in Datadog, where many people can read it |
| Models call only allowed providers, over HTTPS | Sending questions to an unknown company |
| Every MCP server needs a login, blocks unlisted tools, and has a limit and a log | A tool that anyone can use, or use without a trace |
| Every provider has a key, and only as a reference to the vault | A model that cannot answer, or a key in the state or in an issue |
| Every agent needs a login, names its apps, uses HTTPS and has a limit | An agent that anyone can use, or use without end |
| Every model, MCP server and agent removes the caller's token | Another company receiving a token for this gateway |
| East already has this version, for a plan for west | A change that was never tried |

To allow a new provider or a higher limit, change the rules in `ci/check_plan.py` in the same pull request.

| Safeguard | Why |
|---|---|
| Nothing is applied without an approved plan | Someone has read the changes first |
| A plan is refused if the files or the state changed after it was made, and works only once | What is applied is what was reviewed |
| Only people with write access can decide | Others may comment, but not deploy |
| A plan that deletes or replaces something needs `deletes` in the comment | An edit should not remove something by surprise |
| When something is deleted, the models move first and the old item is deleted after | Otherwise the model would still use what is being deleted |
| It stops if a state file is missing | Terraform would create a second AI Gateway |
| One deployment at a time | State in Git has no lock |
| The state is committed even if the apply fails partway | Terraform must know what it already created |

The pipeline covers Konnect only. The gateways run on this Mac, which GitHub cannot reach, so changes to
`compose.yaml` or `haproxy.cfg` still need `docker compose up -d` here, and so does `bash tests/test.sh`.

**By hand**, if GitHub is unavailable. Run `git pull` first, and commit the state afterwards:

```bash
export TF_WORKSPACE=east
terraform -chdir=terraform plan -out=saved.tfplan
terraform -chdir=terraform apply saved.tfplan
unset TF_WORKSPACE
```

Each saved plan works once. To replace something the models and MCP servers use, such as the login, first run
both commands with `-target=konnect_ai_gateway_model.chat -target=konnect_ai_gateway_model.by_name -target=konnect_ai_gateway_mcp_server.team -target=konnect_ai_gateway_agent.team`
added to the plan, then run them again without it.

The certificate is valid for 365 days. To replace it, run build step 1, deploy `both` with the comment `approve both deletes`,
then `docker compose up -d --force-recreate`. The gateways disconnect from Konnect in between, but keep
answering with the setup they have.
