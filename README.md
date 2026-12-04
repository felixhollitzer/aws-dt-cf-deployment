# Dependency-Track test environments on AWS

Throwaway [OWASP Dependency-Track](https://dependencytrack.org/) 5.2.x environments in `eu-central-1`.
Each environment is one CloudFormation stack, `dt-test-<env>`. It is reachable at `https://<elastic-ip>`
from a list of IP ranges only, uses a self-signed certificate and local accounts only, and goes away
with all its data when the stack is deleted. Several environments can exist at once. CloudFormation
holds all state, so nothing has to be set up first (no state bucket). The stack creates no IAM
resources and stores no secrets in AWS.

Repository: <https://github.com/felixhollitzer/aws-dt-cf-deployment>

```bash
git clone https://github.com/felixhollitzer/aws-dt-cf-deployment.git
```

```bash
cd aws-dt-cf-deployment && ./dt up ENV=alice CIDRS=203.0.113.0/24
```

## 1. What this deploys

![Architecture: clients in the allowed ranges reach the Elastic IP on TCP 443; inside a VPC with one public subnet, one EC2 instance runs Caddy, the Dependency-Track frontend and API server, and PostgreSQL; the security group and Caddy both allow only AllowedCidrs; the instance reads AllowedCidrs and ExpiresAt from the stack metadata every minute; there are no IAM resources and no SSH or Systems Manager access; one CloudFormation stack creates and deletes it all](docs/images/architecture.svg)

Per environment (`template.yaml`):

- **Network:** its own VPC with one public subnet in the first Availability Zone, an internet gateway
  and a route table. There is no NAT gateway, VPC endpoint or load balancer, and no IPv6.
- **Security group:** inbound **TCP 443 only, from the allowed ranges only** (`AllowedCidrs`, one rule
  per range). No port 80 and no SSH.
- **Elastic IP:** it exists before the instance boots, so the setup knows its address.
- **One EC2 instance:** Graviton `t4g.large`, Amazon Linux 2023, encrypted gp3 root volume, IMDSv2 only,
  **no instance profile** (nothing on it has AWS credentials). Nobody can log in: no SSH, no key pair,
  and the setup removes the preinstalled SSM Agent. Docker Compose runs four containers on it:
  - **Caddy** terminates TLS on 443 with a self-signed certificate for the Elastic IP. It answers only
    the allowed ranges, the same list as the security group, and sends `/api/*` to the API server
    and everything else to the frontend.
  - **Dependency-Track frontend** and **API server** (`dependencytrack/frontend`, `dependencytrack/apiserver`).
  - **PostgreSQL**, on the same host. Data, Dependency-Track's encryption key (KEK) and file storage
    live under `/var/lib/dependency-track/`.
- **Stack metadata `DtSync`** (`AllowedCidrs`, `ExpiresAt`): a timer on the instance reads it every
  minute, without credentials. Caddy follows `AllowedCidrs`, and once `ExpiresAt` has passed the
  instance powers itself off; EC2 then stops it (`InstanceInitiatedShutdownBehavior: stop`).

### Inside the instance

![Inside the EC2 instance: Caddy on 443 checks AllowedCidrs and forwards /api/* to the API server and everything else to the frontend; the API server reaches PostgreSQL on an internal network; data lives in bind mounts under /var/lib/dependency-track on the encrypted EBS volume; dt-sync.timer applies AllowedCidrs and ExpiresAt every minute](docs/images/instance.svg)

### Lifecycle

`./dt up` returns only after the instance reports that Dependency-Track answers over HTTPS
(CloudFormation `CreationPolicy` with `cfn-signal`). A failed setup rolls the whole stack back.

![Lifecycle: ./dt up deploys the stack, the instance sets itself up and signals CloudFormation with the certificate fingerprint; you log in as admin and set a new password; every minute the instance reads AllowedCidrs and ExpiresAt; after ExpiresAt it powers itself off; ./dt up extends it; ./dt down deletes the stack](docs/images/lifecycle.svg)

<details>
<summary>The request path as a Mermaid diagram (text version)</summary>

```mermaid
flowchart LR
  client["Browser or CI runner<br/>inside AllowedCidrs"]
  subgraph stack["Stack dt-test-ENV in eu-central-1"]
    eip["Elastic IP<br/>security group: TCP 443 from AllowedCidrs only"]
    subgraph ec2["EC2 instance: Amazon Linux 2023, Docker Compose, no IAM role"]
      caddy["Caddy<br/>TLS with self-signed certificate<br/>403 outside AllowedCidrs"]
      fe["Frontend :8080"]
      api["API server :8080<br/>health :9000 stays internal"]
      pg[("PostgreSQL")]
      sync["dt-sync.timer<br/>every minute"]
    end
  end
  cfn["CloudFormation API<br/>stack metadata DtSync:<br/>AllowedCidrs, ExpiresAt"]
  client -- "https://elastic-ip" --> eip --> caddy
  caddy -- "/api/*" --> api
  caddy -- "everything else" --> fe
  api --> pg
  sync -. "cfn-get-metadata, no credentials" .-> cfn
  sync -. "allowlist; power off after ExpiresAt" .-> caddy
```

</details>

## 2. Prerequisites

- **AWS CLI v2.**
- **bash** (3.2 or later) with the usual tools (`sed`, `awk`, `grep`, `gzip`, `base64`). macOS and
  Linux have them; on Windows use Git Bash (see [Windows](#windows)). `./dt cert` also needs
  `openssl`.
- **AWS credentials** for `eu-central-1` (profile, SSO or environment variables, as usual for the AWS
  CLI) that may manage CloudFormation stacks (including change sets and the `AWS::LanguageExtensions`
  transform) and EC2 (VPC, subnet, internet gateway, route table, security group, network interface,
  Elastic IP, instances and their console output), and read the public SSM parameter of the
  Amazon Linux AMI (`ssm:GetParameters`, used by CloudFormation for `LatestAmiId`). **No IAM
  permissions** are needed: the stack creates no roles, instance profiles or policies.
- **The IP ranges to allow:** the public egress addresses of the testers (office, VPN) and of the
  CI runners that upload BOMs, as IPv4 CIDRs.
- **Quotas:** every environment uses one VPC, one internet gateway and one Elastic IP. The default
  quotas are 5 of each per region, and the default VPC counts against the VPC quota. Plan for about
  four environments at once, or ask for higher quotas in Service Quotas.
- For `./dt lint` only: `cfn-lint`, `checkov` and optionally `shellcheck`
  (for example `python3 -m pip install cfn-lint checkov`).

### Windows

`./dt` is a bash script. On Windows it runs in **Git Bash**, which comes with
[Git for Windows](https://gitforwindows.org/) and brings bash, `openssl` and the other tools along.
Install the Windows version of AWS CLI v2 next to it.

- In Git Bash, use `./dt` exactly as shown in this README.
- From PowerShell or cmd, `.\dt.cmd` runs the same script with Git Bash. In PowerShell, quote every
  argument that contains a comma: PowerShell splits it there, and `./dt` then refuses the rest as
  an unexpected argument.

  ```powershell
  .\dt.cmd up ENV=alice 'CIDRS=203.0.113.0/24,198.51.100.7/32'
  ```

- WSL works too, like Linux, with the Linux version of the AWS CLI and its own credentials.

`.gitattributes` keeps LF line endings in the checkout, also with Git's Windows default
`core.autocrlf=true`; the scripts and the files embedded into the template need them. In
PowerShell, call `curl.exe` rather than `curl`, which is an alias of `Invoke-WebRequest` in Windows
PowerShell 5.1.

## 3. Quick start

Create an environment. `CIDRS` lists the only ranges that can connect. This takes a while: `./dt up`
waits until Dependency-Track answers over HTTPS (usually 10–15 minutes; CloudFormation allows up
to 45).

```bash
./dt up ENV=alice CIDRS=203.0.113.0/24,198.51.100.7/32 TTL=48
```

It prints the URL, the certificate fingerprint and the result of the security group check.

**Log in right away** as `admin` with the password `admin`; Dependency-Track then asks for a new
password. Until you have done that, anyone in the allowed ranges could log in with the default
password. Keep the new password in your team's password manager: there is no way to read or reset
it from AWS.

Then create the accounts in the UI (see [Accounts](#accounts)): one account for each tester, and
a team `ci` with an API key for BOM uploads. Download the certificate for scripts and CI (from inside
an allowed range):

```bash
./dt cert ENV=alice
```

CI uploads use the API key of team `ci` (keep it in a masked CI secret, here `DT_API_KEY`) and must
run from inside an allowed range:

```bash
curl --cacert certs/alice.pem -H "X-Api-Key: $DT_API_KEY" \
  -F autoCreate=true -F projectName=demo -F projectVersion=1.0 -F bom=@bom.json \
  https://<elastic-ip>/api/v1/bom
```

When the test is over, delete everything, including all data:

```bash
./dt down ENV=alice
```

Other commands: `./dt list` shows all environments with their expiry, `./dt info ENV=alice` the
stack outputs, instance state, fingerprint and security group check, `./dt preview ENV=alice ...`
the change set of an `up` without running it, and `./dt help` lists everything, including all
settings.

## 4. Trusting the self-signed certificate

Every environment has its own self-signed certificate for its Elastic IP. The certificate is valid
until `ExpiresAt` plus 30 days, as computed at creation. **A new environment means a new IP and a new
certificate**; trust is per environment.

- **The fingerprint comes from CloudFormation:** the instance sends the certificate's SHA-256
  fingerprint as the unique ID of its success signal, so it appears in the stack events. `./dt up`
  and `./dt info` print it from there.
- **Browsers** will warn. Before accepting, compare the certificate's SHA-256 fingerprint (in the
  browser's certificate viewer) with the one from `./dt info ENV=<env>`. Accept only if they match.
- **CI and scripts:** `./dt cert ENV=<env>` fetches the certificate from the server and saves it to
  `certs/<env>.pem` only if its fingerprint matches the one in the stack events. It works only from
  inside the allowed ranges. Then trust exactly that certificate, for example with
  `curl --cacert certs/<env>.pem`, or with the custom CA / truststore option of your CI tool.
- **Never disable certificate checks** (`curl -k`, `--insecure`, `verify=False`, and so on). A
  disabled check would also accept an attacker's certificate.

The private key is created on the instance and never leaves it.

## 5. Access model

### Who can reach the dashboard

The dashboard and the REST API share one port, TCP 443, and only the ranges in `AllowedCidrs`
reach it. Two independent checks enforce the list:

1. **Security group:** one inbound rule per allowed range, TCP 443 only, and no other inbound rule.
   Packets from any other address never reach the instance; the connection times out. There is no
   other open port: no HTTP, no SSH, and no direct access to the API server's health port or to
   PostgreSQL. The VPC has no IPv6.
2. **Caddy:** checks the client address again and answers `403 Forbidden: <address> is not in the
   allowed ranges of this environment.` to anything outside the list. The instance reads the list
   from the stack every minute, so a change through `./dt up CIDRS=...` reaches Caddy within about
   a minute; the security group changes at once.

`./dt up` and `./dt info` compare the security group's actual inbound rules with `AllowedCidrs`
and warn about anything else, for example a rule someone added in the EC2 console (CloudFormation
neither removes nor reports such rules). `0.0.0.0/0` is refused by `./dt` and by the template.

- **CI** must upload from inside the allowed ranges: self-hosted runners, or runners with fixed
  egress IPs. Shared cloud runners with changing addresses do not work, and opening the environment
  to them is not the intended use.
- **No access to the instance:** no SSH (no port, no key pair) and no AWS Systems Manager. The
  instance has no instance profile, and the setup removes the SSM Agent that Amazon Linux 2023 ships
  with, so Session Manager and Run Command cannot reach it even where the account has Default Host
  Management Configuration turned on. Administration happens in Dependency-Track itself, as
  `admin`; debugging uses the stack events and the serial console (see Troubleshooting).

### Accounts

Accounts are local only; there is no OIDC or LDAP. The stack creates none: every environment starts
with Dependency-Track's default account `admin` / `admin`, and Dependency-Track forces a new password
at the first login. Do that right after `./dt up` (see Quick start), then create the rest in the UI
under **Administration → Access Management**:

- **Testers:** under **Teams**, create a team `testers` and give it these permissions:
  `VIEW_PORTFOLIO`, `PORTFOLIO_MANAGEMENT`, `BOM_UPLOAD`, `PROJECT_CREATION_UPLOAD`,
  `VIEW_VULNERABILITY`, `VULNERABILITY_ANALYSIS`, `VIEW_POLICY_VIOLATION`,
  `POLICY_VIOLATION_ANALYSIS`, `POLICY_MANAGEMENT` (no access, system or secret management). Under
  **Managed Users**, create one account per tester with **User must change password at next login**
  switched on, and add it to `testers`. Hand out the initial passwords through your password manager.
- **CI:** under **Teams**, create a team `ci` with only `BOM_UPLOAD` and `PROJECT_CREATION_UPLOAD`,
  and generate an API key in its **API Keys** section. Put it into a masked CI secret.
- **`admin`** stays the break-glass account for administration and emergencies.

**Secrets** exist only inside Dependency-Track (its database on the instance). Nothing secret is in
AWS: the template, parameters, outputs, user data and logs contain none, and the access log redacts
`X-Api-Key`. They disappear with the environment.

## 6. Parameters

`./dt up` sets the parameters from its `KEY=VALUE` arguments (or from a `PARAMS=` file such as
`params.example.json`; arguments win). Variables in your shell are not read, so an `ENV` set there
cannot pick an environment by accident, and unknown settings such as a mistyped `CIDR=` are
refused. On an existing environment, `./dt up` changes only what can change without rebuilding the
instance and ignores creation-only settings, with a warning.

| Parameter | Setting | Default | Changeable later | Description |
| --- | --- | --- | --- | --- |
| `EnvName` | `ENV` | (required) | no | 1–24 lowercase letters, digits, hyphens. Stack `dt-test-<EnvName>`. |
| `AllowedCidrs` | `CIDRS` | (required) | yes | The only IPv4 CIDRs that reach TCP 443, comma-separated; enforced by the security group and by Caddy. Checked by `scripts/check-cidrs.sh`: no host bits, no duplicates, no `/0`, and no two ranges that map to the same `Fn::ForEach` logical ID (such as `1.12.3.0/24` and `11.2.3.0/24`). |
| `ExpiresAt` | `TTL` (hours) | now + 72 h | yes | ISO 8601 UTC. After this time the instance powers itself off and stops; also the `expires-at` tag used by `destroy-expired`. 1–720 hours from now. |
| `InstanceType` | `INSTANCE_TYPE` | `t4g.large` | yes (stop and start) | `t4g.large` or `t4g.xlarge`. |
| `VolumeSizeGb` | `VOLUME_GB` | `40` | no | gp3 root volume, 20–500 GB. |
| `ApiServerImageTag` | `PARAMS` file | `5.2.2` | no | `dependencytrack/apiserver` tag. |
| `FrontendImageTag` | `PARAMS` file | `5.2.2` | no | `dependencytrack/frontend` tag. |
| `PostgresImageTag` | `PARAMS` file | `18.7-alpine` | no | Official `postgres` image tag. |
| `CaddyImageTag` | `PARAMS` file | `2.11.9-alpine` | no | Official `caddy` image tag. |
| `LatestAmiId` | `PARAMS` file | `/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64` | no | SSM parameter naming the Amazon Linux 2023 ARM64 AMI. |
| `PinnedAmiId` | (set by `./dt up`) | empty | (automatic) | On updates, `./dt up` sets the AMI the instance already runs. CloudFormation resolves `LatestAmiId` again on every update, and a newer AMI would otherwise replace the instance. |

Stack tags, propagated to the resources: `project=dependency-track-test`, `environment=<env>`,
`owner` (`OWNER=`, default `$USER`), `managed-by=cloudformation`, `expires-at=<ExpiresAt>`.

Other settings: `DEBUG=1` (keep a failed stack, `--disable-rollback`), `REGION`
(default `eu-central-1`), `DRY_RUN=1` and `GRACE_HOURS` (`./dt destroy-expired`).

## 7. Limits

- **One instance, no backups, no high availability.** The data is lost when the stack is deleted or
  the instance is replaced. Updates that would replace the instance (for example a different volume
  size) fail and roll back, because the network interface is still attached to the old instance.
  Create a new environment instead.
- **Settings are applied at first boot.** Image tags and sizes are set up once. Accounts are created
  and managed in the UI as `admin`.
- **The default `admin` password is valid until the first login.** Between `./dt up` and that login,
  anyone in the allowed ranges could use it. Keep the ranges narrow and log in right away.
- **Vulnerability data fills in over time.** A fresh environment first downloads the vulnerability
  databases, so analysis results appear gradually. Note: the NVD mirror in Dependency-Track 5.2.x
  downloads NIST's public JSON feeds and has no API key setting, so an NVD API key does not apply
  here. Other sources (OSV, GitHub Advisories) are off by default and can be enabled in the
  administration settings.
- **A failed setup rolls the whole stack back** unless you use `DEBUG=1` (see Troubleshooting).
- **Nobody can log in to the instance.** Container logs, the database and the files on the instance
  are out of reach. A running environment is used and administered through Dependency-Track only;
  one that misbehaves is replaced, not repaired.
- **Expiry stops, it does not delete.** Within a minute after `ExpiresAt`, the instance powers itself
  off and EC2 stops it. Disk and IP keep costing until `./dt down` (or `./dt destroy-expired`). Run
  `./dt up` again to extend the TTL; it also starts a stopped instance. The certificate stays valid
  until the original `ExpiresAt` plus 30 days. If the instance cannot reach the CloudFormation API,
  it keeps its current allowlist and does not power off; the security group still applies.
- **IPv4 only**, one region (`eu-central-1` by default), and about four environments at once with
  default quotas (see Prerequisites).
- Burstable `t4g` instances bill extra if their CPU stays above the baseline for a long time (see Costs).

## 8. Costs

All prices: USD, AWS list prices for eu-central-1 (Frankfurt), checked 2–4 December 2026, excluding tax,
support plans, Savings Plans, free-tier credits and data transfer. 730 hours per month. "est." marks
estimates. Prices change; confirm in the AWS Pricing Calculator before committing a budget.

**Always on:** nothing. CloudFormation itself is free for AWS resource types and keeps the state.

**Per test environment, while it exists**

| Item | USD/hour | Note |
| --- | --- | --- |
| EC2 t4g.large (2 vCPU, 8 GB, Graviton) | 0.0770 | on-demand |
| EBS gp3 40 GB | 0.0052 | est. unit price |
| Public IPv4 (Elastic IP) | 0.0050 | |
| VPC, security group | 0.0000 | |
| **Total** | **0.0872** | |

| Usage | USD |
| --- | --- |
| One 8-hour test day | 0.70 |
| A 50-hour test week | 4.36 |
| Running for a full month (730 h) | 63.67 |
| Stopped at expiry but not deleted (disk, IP) | about 7.46 per month |
| With `InstanceType = t4g.xlarge` | 0.1642 per hour |

After `./dt down` nothing of the environment keeps costing money. Burstable t4g instances bill extra if CPU
stays above the baseline for long (for example during large BOM imports); use `t4g.xlarge` for load tests.

## Operations

### Extending, changing, stopping

- **Extend:** `./dt up ENV=alice TTL=24` sets `ExpiresAt` to now + 24 hours. It updates the stack
  (the instance picks the new time up within a minute) and the `expires-at` tag, and starts the
  instance if it had already stopped. Dependency-Track needs a few minutes after a start.
- **Change the allowed ranges:** `./dt up ENV=alice CIDRS=...` replaces the list. The security group
  changes at once, Caddy within about a minute. Omit `CIDRS` to keep the list.
- **Bigger instance:** `./dt up ENV=alice INSTANCE_TYPE=t4g.xlarge`. CloudFormation stops and starts
  the instance; the data stays.
- Run `./dt preview` with the same settings first to see the change set.

### Troubleshooting

There is no shell on the instance and no way to read container logs (see Access model). What is left
are the stack events and the instance's serial console:

- **Stack events:** a failed setup signals failure with the unique ID `failed-<step>`, for example
  `failed-start-containers` or `failed-sync-settings`. `./dt up` prints the failure events.
- **Serial console:** a failed setup writes `DT-SETUP-FAILED step=...` and the last 40 lines of its
  own output (`DT-SETUP-LOG ...`) to the serial console. When the containers were already starting,
  those lines include each container's state, for example `apiserver  Exited (1)` or
  `Up 3 minutes (unhealthy)`. `./dt up` prints these lines after a failure, and
  `./dt console ENV=alice` shows the whole console output (boot, cloud-init and these lines). The
  setup prints no secret values; container logs are not copied to the console because they can
  contain data. An instance that powers itself off at expiry writes `DT-EXPIRED ...` there.
- **Keep the failed instance:** without `DEBUG=1` the stack rolls back and deletes the instance;
  `./dt down` then removes the leftover `ROLLBACK_COMPLETE` stack. With `DEBUG=1` the stack and the
  instance stay, so `./dt console` keeps working; delete them with `./dt down` afterwards. A kept
  instance still powers itself off at `ExpiresAt`.
- **Connection times out:** your address is not in `AllowedCidrs` (the security group drops it).
  Compare your public IP with the list in `./dt info`.
- **`403 Forbidden: <address> is not in the allowed ranges`:** the security group let the request
  in, but Caddy's list does not contain the address shown. Right after `./dt up CIDRS=...`, wait a
  minute. Otherwise `./dt info` shows whether the security group has a rule that is not in
  `AllowedCidrs`.
- **After a successful setup**, check from inside an allowed range that the API answers:
  `curl --cacert certs/alice.pem https://<elastic-ip>/api/version`. Anything beyond that is visible
  only in Dependency-Track itself, as `admin`. A broken environment is replaced: `./dt down`, then
  `./dt up`.

### Deletion

`./dt down` deletes the stack and waits until it is gone, then deletes `certs/<env>.pem`. Nothing
of the environment is left in AWS: no secrets, parameters or roles exist outside the stack.

## Cleaning up expired environments

Expired environments are cleaned up by hand. `./dt destroy-expired` lists all `dt-test-*` stacks
and deletes those whose `expires-at` tag is in the past, one after another, the same way as
`./dt down`. Run it with `DRY_RUN=1` first to see what it would delete.
`GRACE_HOURS=n` keeps stacks until n hours past their expiry, and stacks without a valid tag are
left alone.

```bash
./dt destroy-expired DRY_RUN=1
```

## Development

- `files/` holds the sources of what runs on the instance: `docker-compose.yml`, `Caddyfile`,
  `bootstrap.sh` (host setup, certificate, containers, HTTPS check) and `dt-sync.sh` (allowlist and
  expiry from the stack metadata, every minute). `./dt build` embeds them, gzip-compressed and
  base64-encoded, into the `AWS::CloudFormation::Init` metadata of `template.yaml`. As plain text the
  template would exceed the 51,200 bytes that `aws cloudformation deploy` accepts without an S3
  bucket. Edit `files/`, then run `./dt build`; never edit the blobs.
- `./dt lint` checks that the template contains the current `files/`, that it is below 51,200 bytes,
  and runs `cfn-lint`, `checkov` and `shellcheck`. `./dt up` refuses an out-of-date template.
- `./dt` is a plain bash script; its helpers are in `scripts/` (`embed-files.sh`, `expires-at.sh`,
  `check-cidrs.sh`). `dt.cmd` only starts it with Git Bash.
- `pre-commit install` enables the hooks in `.pre-commit-config.yaml` (`cfn-lint` and the embed check).
- The diagrams in `docs/images/` are drawn with [Excalidraw](https://excalidraw.com). Each `.svg`
  embeds its scene, and the `.excalidraw` file next to it is the same scene as a source file. To
  change one, open the `.excalidraw` file (or the `.svg`) at excalidraw.com, edit it, and export it
  again as SVG with "Embed scene" switched on, under the same name. Also save the `.excalidraw` file.
- `checkov` does not expand `Fn::ForEach`, so it does not see the ingress rules (TCP 443 only, from
  the checked CIDRs).

## Verification notes

Checked against the documentation and, where possible, by running things:

- Dependency-Track 5.2.2 settings, ports and REST endpoints:
  [production guide](https://dependencytrack.github.io/docs/next/guides/administration/deploying-to-production/),
  [database](https://dependencytrack.github.io/docs/next/guides/administration/configuring-database/),
  [file storage](https://dependencytrack.github.io/docs/next/reference/configuration/file-storage/),
  [secret management](https://dependencytrack.github.io/docs/next/guides/administration/configuring-secret-management/)
  and the OpenAPI document of 5.2.2. The default login `admin` / `admin` answering
  `FORCE_PASSWORD_CHANGE`, the menu names and the option "User must change password at next login"
  were checked against the running 5.2.2 images.
- The whole instance setup (Compose stack, Caddy, certificate, HTTPS check, re-runs) was run locally
  against the real images, with a stand-in for `cfn-get-metadata`. So was the allowlist: Caddy
  answered 403 to an address outside the list, 200 once `dt-sync.sh` had added it, and 403 again
  after it was removed; invalid metadata changed nothing, and an expired `ExpiresAt` triggered the
  power-off command.
- CloudFormation helper scripts without credentials: the AWS documentation of `cfn-init`,
  `cfn-signal` and `cfn-get-metadata` says they need none; CloudFormation then limits the call to
  the stack the instance belongs to. Caddy's `remote_ip` matcher and the expansion of `{$VAR}` into
  several values before parsing are from the Caddy documentation.
- All image tags have `linux/arm64` builds. Docker Compose comes from Docker's
  `docker/compose-bin` image, pinned by digest, because Amazon Linux 2023 does not package it.
- `cfn-lint` and `checkov` pass on the template, including the local `AWS::LanguageExtensions`
  transform. `./dt` was tested with a stub in place of the AWS CLI, under bash 5 and bash 3.2, and in
  a mode that imitates Windows (CRLF output from the AWS CLI and `openssl`, Windows paths from
  `cygpath`). `./dt cert` was also run with the real `openssl` against the local Caddy. Nothing here
  has been deployed to AWS yet.

Open points, marked `TODO(verify)` where they occur:

1. **Root device name** of the AL2023 ARM64 AMI (`/dev/xvda` in `BlockDeviceMappings`). Check with
   `aws ec2 describe-images --region eu-central-1 --image-ids $(aws ssm get-parameter --region eu-central-1 --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 --query Parameter.Value --output text) --query 'Images[0].RootDeviceName'`.
2. **Signal IDs in the stack events:** that the status reason of the `Instance` signal events
   contains the unique ID: the certificate fingerprint on success (`./dt up`, `./dt info` and
   `./dt cert` read it from there) and `failed-<step>` on failure. Also that the `DT-SETUP-...` lines
   reach `./dt console`.
3. **`t4g` in the first Availability Zone** of the account (`!Select [0, !GetAZs ""]`). Check with
   `aws ec2 describe-instance-type-offerings --region eu-central-1 --location-type availability-zone --filters Name=instance-type,Values=t4g.large,t4g.xlarge`.
4. **`PinnedAmiId` on updates:** that switching `ImageId` from `LatestAmiId` to the same AMI through
   `PinnedAmiId` leaves the instance untouched. `./dt preview ENV=<env>` on an existing environment
   should not list `Instance` with replacement.
5. **No Systems Manager registration:** that the setup finds the AMI's SSM Agent as the RPM
   `amazon-ssm-agent` and removes it, so the instance never becomes a managed node. Check with
   `aws ssm describe-instance-information --region eu-central-1 --filters Key=InstanceIds,Values=<instance-id>`,
   which should return an empty list.
6. **Windows:** `./dt` in Git Bash and `.\dt.cmd` were not run on a Windows machine. On the first
   use there, run `./dt help` and `./dt list` in Git Bash, and `.\dt.cmd list` in PowerShell
   (`dt.cmd` expects Git for Windows in its default location).
7. **Client addresses at Caddy** on the AMI's Docker version. Docker keeps the client's address
   for published ports (checked locally with Docker 29). If the AMI's Docker behaved differently,
   the check fails closed: every request gets 403 with a private address in the message. On the
   first deployment, open the dashboard from an allowed address.
8. **Expiry and allowlist updates** after `./dt up TTL=...` or `CIDRS=...`: that the instance picks
   up the new `DtSync` metadata within a minute (open the dashboard from a newly added range; a
   stopped instance's console shows `DT-EXPIRED`).
