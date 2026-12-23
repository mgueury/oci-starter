---
name: starter
description: Create application programs and OCI Starter projects for Oracle Cloud Infrastructure. To recognize an OCI Starter project, check whether starter.sh is present in the project root. Use when a user asks to create or build a program/project using OCI Starter, asks for an OCI Starter architecture, or says "deploy with OCI Starter" / "deploy with oci starter". Collect only the architecture choices needed, download the matching OCI Starter archive, and implement the requested application in its src/app directory.
---

# OCI Starter Skill

Decide whether the user requested an OCI Starter scaffold:

- When the user asks to create or build a program or project **using OCI Starter** (including "using the OCI Starter skill"), create the OCI Starter project and follow **Create with OCI Starter** below.
- When OCI Starter is not part of the requested project, create the requested application first. Treat a later request to deploy it with OCI Starter as an explicit transition to **Create with OCI Starter**.

Creating or downloading a scaffold never authorizes OCI provisioning, Terraform, or deployment of cloud resources.

## Build the application

1. Clarify the product only if the request lacks essential behavior, data, users, or interface information. Otherwise start building.
2. Choose the smallest appropriate application stack. When OCI Starter is already in scope, keep the implementation compatible with the selected language, framework, UI, database, and deployment target.
3. Create clean, runnable source code with an appropriate README and local validation. Do not pretend an OCI resource exists.

### Default OCI Starter interface

Every OCI Starter application uses the same default interface: a UI paired with a REST interface. The REST interface exposes two APIs:

- a department API that retrieves `DEPT` department data from the database when the selected architecture includes one; and
- a program-description API that returns a description of the installed starter program.

Keep this interface in place unless the user explicitly requests a different one. Follow the generated scaffold's conventions for the API paths, response shapes, and UI integration; do not invent a separate default contract.

## Create with OCI Starter

The `$HOME/.oci_starter_profile` file is a Bash script, not a dotenv file. OCI Starter sources it after the project `terraform.tfvars`, so an `export TF_VAR_<name>=...` value is a user-level override for the matching Terraform input. It commonly contains direct exports and conditional exports. For example:

```bash
if [ "$TF_VAR_compartment_ocid" = "__TO_FILL__" ] || [ -z "$TF_VAR_compartment_ocid" ]; then
  export TF_VAR_compartment_ocid="ocid1.compartment.oc1..."
fi
export TF_VAR_public_ip_filters='["203.0.113.10/32"]'
```

This example uses placeholder values only. Never source or execute the profile to inspect settings, and never print its values. OCI Starter tooling may source it when it runs.

To determine whether a setting is profile-backed, inspect the script structurally for an assignment or `export` to its exact name, checking both `setting` and `TF_VAR_setting`. Count direct and conditional exports as profile-backed. Do not try to evaluate shell conditions, expand variables, or infer the final value: a conditional export may deliberately preserve a value already supplied by the environment.

When the user requests an OCI Starter project, first identify whether an existing project already has a compatible OCI Starter scaffold. If not, conduct a short, conditional architecture interview. Ask only unresolved decisions:

- workload and exposure: public/private compute, Kubernetes, Hosted Application, function, container instance, instance pool, HPC, data science, or OIC;
- language and framework; UI/API type; database requirement;
- for Kubernetes: managed vs virtual nodes;
- for Java: framework, JVM, and Java version;
- for database: type, licensing, and whether Kubernetes installation is needed;
- for public HTTPS: TLS strategy; and whether OpenID authentication is required;
- infrastructure delivery: local Terraform, Object Storage Terraform, Resource Manager, or imported Resource Manager; build host if relevant.

Apply the OCI Starter defaults in [references/options.md](references/options.md) unless the user requests an override. Ask only for `language` and `deploy_type` (and decisions genuinely required by the selected target).

### Check Terraform variables before staging and committing

Before any `git add` or `git commit` in an OCI Starter project, including the initial scaffold commit, inspect the project-root `terraform.tfvars` if it exists. Check for actual passwords and other embedded credentials, including values nested in maps or objects. Empty values, known placeholders such as `__TO_FILL__`, and references that contain no embedded credential do not count as secrets. Do not print or log secret values.

When a Terraform input needs a password, keep its project value as `"__TO_FILL__"` and recommend that the user set the matching `TF_VAR_<name>` export in `$HOME/.oci_starter_profile`. Use the profile-inspection rules above to check for an existing setting. Ask the user to enter any missing password locally.

### Scaffold and configure

1. Extract the contents of the generated `starter/` directory from `starter.zip` directly into the Coding Agent project root. The project root must contain the scaffold files themselves (for example, `src/`, `bin/`, and `README.md`), not a nested `starter/` wrapper. Do not create a separate `deployment/oci-starter` wrapper. Do not overwrite an existing nonempty project root: use a dated/suffixed directory or ask the user.
2. Resolve all OCI Starter options by combining user choices and defaults. Before downloading, show the customer every resolved option and its value, clearly marking values that came from defaults. Redact any real secret value. For a setting found through the profile-inspection rules above, label it profile-backed (or conditionally profile-backed when the export is conditional), rather than unset. Identify only values that are neither configured nor profile-backed as required-but-unset. Ask for explicit confirmation that this configuration should be used to download `starter.zip`.
3. Only after that confirmation, run `scripts/oci_starter_url.py` with the resolved values to validate them and print the OCI Starter archive URL. Pass values as `key=value`. Use `--format curl` to emit a safely quoted download command, then run that command to download the archive.
4. Unzip the archive into a temporary location, move the contents of its generated `starter/` directory into the project root, and run `git init` in the project root to create a local Git repository. Run the Terraform variables check above, then create the scaffold baseline commit (for example, `git add -A && git commit -m "Initial OCI Starter scaffold"`) before reading the root `README.md` or making application changes. Use the existing Git identity; if none is configured, report the failure and ask the user to configure it rather than setting an identity. Treat the OCI Starter scaffold as read-only whenever possible: never rename, delete, or broadly reformat generated files.
5. Treat the generated `bin/` directory as strictly read-only. Do not modify, delete, regenerate, or commit changes to it. If the application needs a change that appears to require `bin/`, first use documented configuration or application-layer extension points; explain the blocker if none exist.
6. Find the generated application directory (expected `src/app`; if absent, locate it from the README) and implement or copy the customer program there. Adapt only the files required for the customer application, such as its dependencies, configuration, tests, and health endpoints, following the scaffold's conventions.
   Before editing `src/app`, identify the user instruction that authorizes each intended application change. If none exists, do not edit it.
7. Keep secrets out of source control. Use OCI variables, Vault/secret references, or documented local environment variables as appropriate. When a generated `terraform.tfvars` value is literally `__TO_FILL__`, use the profile-inspection rules above before treating it as undefined. If the profile has a direct or conditional export for either `setting` or `TF_VAR_setting`, report it as profile-backed without reading aloud, copying, or logging its value; let `starter.sh` source the profile rather than copying the secret into source control. For an unset `compartment_ocid` or `public_ip_filters`, first recommend that the user store it as `TF_VAR_compartment_ocid` or `TF_VAR_public_ip_filters` in `$HOME/.oci_starter_profile` instead of `terraform.tfvars`; `public_ip_filters` must be a Terraform list, for example `['203.0.113.10/32']`. If they explicitly prefer project-local configuration, allow them to set it in `terraform.tfvars`. If the profile has neither export and the user does not choose project-local configuration, ask the user to configure the value before deployment.
8. Validate the app using the scaffold's documented local checks. After creating the project, explain concisely what was created, including the project root, scaffold/application layout, changed application files, and exact next deployment command from the generated README. State every resolved option used to create the project (including defaults), not only the options explicitly supplied by the user. Then ask whether the Terraform resource prefix should remain `starter` or be changed to a different lowercase alphanumeric prefix of at most eight characters that starts with a letter. This prefix is defined in `terraform.tfvars`; do not edit that file until the user answers. After confirmation, update only its prefix value and report the change.

Do not run Terraform apply, Resource Manager apply, or any OCI provisioning command without a separate explicit instruction to deploy resources.

## Run OCI Starter commands

When running any `./starter.sh ...` command, follow its execution until it reaches a terminal outcome: success or error. Do not stop monitoring merely because the command is quiet, appears stalled, or runs for a long time. Continue waiting and reporting meaningful output as it becomes available; only report completion after the process exits.

If `./starter.sh build --auto-approve` stops with a JSON configuration report, ask its nonsecret `questions` in chat and resolve those answers through the project's Terraform inputs or the local profile. For a required password, recommend setting the matching `TF_VAR_<name>` in `$HOME/.oci_starter_profile` before retrying. Keep passwords and tokens out of chat and source control.

Treat a request to run `./starter.sh build` or `./starter.sh destroy` as a request for a privileged cloud operation, not as implicit permission to execute it. Before either command:

1. Inspect the generated `README.md`, `terraform.tfvars`, and relevant Terraform configuration to identify the configured resource types and scope. Do not expose credentials or secret values.
2. Tell the end user that the command will connect to OCI over the network and use their locally configured OCI credentials. For `build`, explain that it will run Terraform and create the configured OCI resources, then configure the database and build/deploy the application and UI where the scaffold supports those steps. List the specific resource types expected from the generated configuration. For `destroy`, explain that it will connect to OCI and use those credentials to destroy the Terraform-managed resources associated with the configured prefix; list the resource types expected to be removed.
3. For `./starter.sh build`, request one combined elevated sandbox approval for `./starter.sh build --auto-approve`. The approval question must state both that it performs the cloud operation described above and that it needs outbound network access to OCI using the user's locally configured credentials. State that Terraform changes will be applied noninteractively. Treat approval of this single escalation as the user's explicit permission for the build; do not ask a separate, sequential cloud-operation confirmation. Run it with `require_escalated`; do not first run it in the restricted sandbox, including as a connectivity check. Elevated execution is required so OCI and provider-registry connectivity uses the user's available network access.
4. For `./starter.sh destroy`, ask for explicit cloud-operation permission immediately before running it. Do not run `terraform destroy` or another command that removes OCI resources until the user grants that permission. Then request elevated sandbox permission for the exact `./starter.sh destroy` command, explaining that it needs outbound internet access to OCI. Run the relevant command with `require_escalated` only after its required approval or approvals are granted; do not first attempt it in the restricted sandbox. Report its result and any resource changes it reports.

## Kubernetes cluster access

For projects with `deploy_type=kubernetes`, `./starter.sh env` prepares the local environment for access to the OCI Starter-managed Kubernetes cluster, including `kubectl`. When the user asks to inspect or operate the cluster, run it before the requested `kubectl` command:

```bash
./starter.sh env
kubectl get pods
```

Follow the generated README if it specifies different cluster-access steps. Do not use `kubectl` to change cluster resources without the user's explicit instruction.

## Redeploy application changes

After the project has been successfully created and deployed, use the application-only redeploy path when the only changes since the last deployment are under `src/app/`:

1. Verify the changed-file scope with version-control status/diff when available. If it cannot be verified, ask the user to confirm that only `src/app/` changed; do not assume this is true.
2. Explain that `./starter.sh build app` redeploys only the application portion from `src/app/` and does not run the full Terraform/database/UI build. State that it still needs network access to OCI and uses the user's locally configured OCI credentials to update the deployed application.
3. Request one combined elevated sandbox approval for the exact `./starter.sh build app` command. The approval question must state both that it redeploys the application to OCI using the user's locally configured credentials and that it needs outbound network access. Treat approval of this single escalation as the user's explicit permission for the redeploy; do not ask a separate, sequential cloud-operation confirmation. Run it with `require_escalated` only after that approval is granted; do not first attempt it in the restricted sandbox, including as a connectivity check. Report the result. After a successful redeploy, read `target/done.txt` and show the deployed application URLs again.

## URL helper

Run from the skill directory or give an absolute path:

```sh
python3 scripts/oci_starter_url.py \
  language=java deploy_type=public_compute
```

The helper applies defaults, sends every resolved allowed option as a starter endpoint parameter, and rejects unsupported overrides. It retains the resolved configuration in the output manifest so it can be applied after inspecting the generated README.

## Failure handling

- If an automated destroy is blocked by sandbox or approval review, report the rejection and whether any resources were changed. Do not retry or bypass the rejection through another tool or command. Provide a manual, user-controlled teardown handoff: tell the user to open Terminal, show `cd` with the actual absolute project root safely shell-quoted, run `./starter.sh destroy`, and type `yes` when prompted. Identify the resource prefix and the resources and database data that will be deleted. Keep the interactive confirmation; do not suggest `--auto-approve` for this handoff. Providing these instructions does not mean destruction has run or succeeded.
- If the endpoint download fails, show the HTTP error and retain the intended URL; do not substitute a different template.
- If the generated layout differs from expectations, follow its README and report the difference.
- If an option needed by the desired architecture has no endpoint mapping, state that limitation and inspect the generated README before setting it manually.

## Maintain local catalog metadata

Apply catalog steps only when the application belongs to a Kubernetes installation
that uses the application catalog, or when the user explicitly requests catalog integration.
For standalone compute deployments, skip catalog generation, imports, synchronization,
and catalog-specific folder/prefix identity checks unless explicitly requested. Do not
report skipped catalog work as incomplete deployment work. A bastion alone does not
make an application part of a catalog installation.

For applicable projects, follow [references/catalog-metadata.md](references/catalog-metadata.md)
after creation or meaningful application changes. Use the bundled
`scripts/catalog_metadata.py` helper to collect project/Git facts, validate a proposed
export-format directory and apply ownership-aware updates. Generate a concise user
overview, complete project history, architecture at overview and detailed levels, and
an editable Mermaid diagram. Explain the architecture to an IT reader who is new to
this application, using the structured, application-focused format and balanced
top-to-bottom diagram layout in that reference. Preserve manual edits; report
identity or ownership conflicts.
Write the overview to `generated_description` and retain the manual `description`.
Generation is local: show the explicit catalog import command and laptop synchronization
instructions, but do not import, provision, execute profiles or create commits for metadata.
The existing bastion deployment workflow can automatically import metadata, preserving
the catalog manual description, when the catalog CLI is installed.
