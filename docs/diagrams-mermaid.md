# Architecture and sequence diagrams (Mermaid)

> The eight diagrams of this sample as Mermaid source. GitHub renders them in the page. The same diagrams are embedded in [design.md](design.md). If you change one, change both.
> Names match the repository: `keyd` (the local secret service), `<PREFIX>-launcher` (the release launcher of scheme B), `app-<app>.service` (the application unit).
> Evidence tags: [measured] = result of a test run, [public docs] = from AWS or upstream documentation, [inferred] = reasoning, not tested. The diagrams only show the design. The evidence for each claim is in [design.md](design.md) and [test-results.md](test-results.md).

## Figure 1: Scheme A components (code baked into the Attestable AMI)

The "Build and release" box holds one-time build and approval steps. The "EC2 instance" box shows the runtime calls. Everything inside "Read-only root" is measured into PCR4. The "AWS managed services" box holds KMS, Secrets Manager and Auto Scaling.

```mermaid
flowchart LR
  subgraph BUILD["Build and release (your side)"]
    kiwi["Build host, KIWI<br/>infra/20-build.sh"]
    pcr["pcr_measurements.json<br/>(PCR4 computed offline)"]
    approve["infra/70-release-key.sh<br/>writes PCR4 into the approved list"]
    seal["ci/seal-secret.sh<br/>KMS Encrypt, EC app=#lt;app#gt;"]
  end

  subgraph AWS["AWS managed services"]
    relkey["KMS release key (scheme A)<br/>key policy: PCR4 / PCR12 / PCR13 / VPC / role / app"]
    sm[("Secrets Manager<br/>ciphertext only")]
    asg["Auto Scaling group + launch template<br/>IMDSv2, hop limit 1"]
  end

  subgraph INST["EC2 instance (scheme A prod image)"]
    subgraph RO["Read-only root (dm-verity, covered by PCR4)"]
      app1["app-wallet.service<br/>DynamicUser"]
      app2["app-web.service<br/>DynamicUser"]
      keyd["keyd (root, CapEff 0)<br/>static config: unit -> app"]
      guard["#lt;PREFIX#gt;-imds-guard<br/>nftables: only uid 0 reaches IMDS"]
    end
    tpm["NitroTPM<br/>/dev/tpmrm0"]
    disk[("Data disk /var/lib/#lt;PREFIX#gt;<br/>random key at every boot, dm-crypt")]
  end

  kiwi --> pcr --> approve --> relkey
  seal --> relkey
  seal --> sm
  asg -->|launch| INST
  app1 -->|"UDS GET /v1/secrets/wallet"| keyd
  app2 -->|"UDS GET /v1/secrets/web"| keyd
  keyd -->|GetSecretValue| sm
  keyd -->|"attestation document + ephemeral public key"| tpm
  keyd -->|"Decrypt (Recipient, EC app)"| relkey
  app1 -.-> disk
```

## Figure 2: Scheme B components (code delivered as a signed release package)

Compared with Figure 1, the read-only root holds no application code. It holds `<PREFIX>-launcher` and the verification public key `cosign.pub`. The "Build and release" box adds the CI signing step `ci/sign-release.sh` and a KMS sign key. Release packages sit in S3 under `releases/<app>/` and are unpacked onto the data disk. `keyd` reads the "unit -> app" mapping from the registry.

```mermaid
flowchart LR
  subgraph BUILD["Build and release (your side)"]
    kiwi["Build host, KIWI<br/>AMI holds only OS + keyd + launcher + cosign.pub"]
    approve["infra/70-release-key.sh<br/>writes PCR4 into the approved list (unchanged at release)"]
    signrel["ci/sign-release.sh<br/>tar.gz + manifest + cosign sign-blob"]
    seal["ci/seal-secret.sh"]
  end

  subgraph AWS["AWS managed services"]
    signkey["KMS sign key<br/>ECC_NIST_P256"]
    s3[("S3 releases/#lt;app#gt;/<br/>tar.gz, manifest, .sig, current.json")]
    relkey["KMS release key (scheme B)"]
    sm[("Secrets Manager<br/>ciphertext only")]
  end

  subgraph INST["EC2 instance (scheme B prod image)"]
    subgraph RO["Read-only root (dm-verity, covered by PCR4)"]
      launcher["#lt;PREFIX#gt;-launcher (root, oneshot)<br/>offline signature check + sha256"]
      pub["/etc/#lt;PREFIX#gt;/cosign.pub"]
      keyd["keyd (root, CapEff 0)<br/>registry mode"]
    end
    reg["/run/keyd/registry.json<br/>(root 0600, written only by the launcher)"]
    disk[("Data disk /var/lib/#lt;PREFIX#gt;/apps/#lt;app#gt;/#lt;version#gt;/")]
    app["app-#lt;app#gt;.service<br/>transient unit from systemd-run, DynamicUser"]
    tpm["NitroTPM"]
  end

  kiwi --> approve --> relkey
  signrel -->|kms:Sign| signkey
  signrel -->|"upload, current.json last"| s3
  seal --> relkey
  seal --> sm
  launcher -->|"fetch current.json / manifest / .sig / tar.gz"| s3
  launcher -->|"verify signature"| pub
  launcher -->|unpack| disk
  launcher -->|"1. register"| reg
  launcher -->|"2. start"| app
  app -->|"UDS GET /v1/secrets/#lt;app#gt;"| keyd
  keyd -->|read| reg
  keyd -->|GetSecretValue| sm
  keyd -->|attestation| tpm
  keyd -->|"Decrypt (Recipient, EC app = registered app)"| relkey
```

## Figure 3: Fetching one secret (same for both schemes)

The two `alt` branches are two gates. `keyd` refuses a wrong caller. KMS refuses a wrong image, role, VPC or app. The schemes differ only in the step "decide app".

```mermaid
sequenceDiagram
  autonumber
  participant P as app-wallet.service
  participant K as keyd
  participant S as Secrets Manager
  participant T as NitroTPM
  participant M as KMS release key
  P->>K: GET /v1/secrets/wallet (Unix socket)
  K->>K: SO_PEERCRED -> PID -> /proc/PID/cgroup<br/>accept only 0::/system.slice/app-#lt;app#gt;.service
  K->>K: decide app (A: static config, B: registry)
  alt caller is not a configured or registered app unit, or the app does not match the secret (A)
    K-->>P: 403 unknown-caller / not-allowed
  end
  K->>S: GetSecretValue (#lt;PREFIX#gt;/#lt;s#gt;-wallet)
  S-->>K: ciphertext (encryption context app=wallet)
  K->>T: file lock + clean up stale handles -> attestation document (with ephemeral RSA public key)
  T-->>K: attestation document (signed by Nitro, includes PCRs)
  K->>M: Decrypt (Recipient = attestation document, EncryptionContext app=#lt;app#gt;)
  M->>M: key policy: role, VPC, PCR4 in the list, PCR12 / PCR13 = 0, app context present
  alt any condition fails
    M-->>K: AccessDeniedException or InvalidCiphertextException
    K-->>P: 403 kms-denied
  end
  M-->>K: CiphertextForRecipient (encrypted to the ephemeral public key)
  K->>K: local CMS decrypt (the ephemeral private key is written as a 0600 file to /dev/shm (tmpfs) for openssl and deleted right after use)
  K-->>P: 200, body = plaintext
```

## Figure 4: Scheme B deployment sequence (release -> boot -> fetch secret)

CI only talks to S3 and the KMS sign key. On the instance, `<PREFIX>-launcher` runs at boot (or on `systemctl restart <PREFIX>-launcher`) and deploys each app named in `current.json`. If any step fails, the launcher does not start the app, does not register it, stops the old instance of that app, and writes the reason to the serial console and the log.

```mermaid
sequenceDiagram
  autonumber
  participant CI as CI (ci/sign-release.sh)
  participant SK as KMS sign key
  participant S3 as S3 releases/wallet/
  participant L as #lt;PREFIX#gt;-launcher
  participant R as registry.json
  participant U as app-wallet.service
  participant K as keyd
  CI->>CI: pack wallet-1.1.0.tar.gz, compute sha256, write manifest
  CI->>SK: cosign sign-blob (--tlog-upload=false)
  CI->>S3: upload tar.gz, manifest, .sig
  CI->>S3: last, set current.json -> wallet-1.1.0.manifest.json
  Note over L: trigger: instance boot, or systemctl restart #lt;PREFIX#gt;-launcher
  L->>S3: fetch current.json -> manifest -> .sig
  L->>L: verify ECDSA P-256 offline with the cosign.pub baked into the image
  alt no signature / wrong signature / invalid manifest
    L->>U: stop the old instance, remove it from the registry
    Note over L: deny bad-signature / bad-manifest
  end
  L->>S3: fetch tar.gz
  L->>L: check sha256 = value in the manifest, check member paths, unpack to /var/lib/#lt;PREFIX#gt;/apps/wallet/1.1.0/
  alt sha256 mismatch or invalid package content
    Note over L: deny bad-artifact (not started, not registered)
  end
  L->>R: register app-wallet.service -> wallet 1.1.0
  L->>U: systemd-run --unit app-wallet (DynamicUser, keyd socket mounted read-only)
  alt systemd-run fails
    L->>R: remove the registration (deny start-failed)
  end
  U->>K: GET /v1/secrets/wallet
  K->>R: look up unit -> app
  K-->>U: 200 (through the KMS flow of Figure 3)
```

## Figure 5: Scheme A deployment sequence (build -> approve -> start -> fetch secret)

The application code is part of the read-only root, so there is no launcher, no registry and no S3 download. The `alt` branch is a modified image ([measured] `403 kms-denied` for all three applications).

```mermaid
sequenceDiagram
  autonumber
  participant OPS as ops machine (lp/10-deploy.sh)
  participant B as build host
  participant K as KMS release key
  participant I as instance
  participant U as app-wallet.service
  participant KD as keyd
  OPS->>B: send lp/apps/#lt;app#gt;/ through SSM
  B->>B: build the UKI and the dm-verity read-only root (application and keyd configuration are inside)
  B-->>OPS: raw image + PCR4 computed offline
  OPS->>OPS: upload, register the AMI
  OPS->>K: key policy approves this PCR4
  Note over OPS,K: approve first, then start the instance
  OPS->>I: the ASG starts the instance from the pinned launch template version
  I->>I: verity checks the root, the TPM records PCR4
  alt the image was changed
    Note over I,K: PCR4 is not in the approved list, KMS refuses the later Decrypt
  end
  I->>KD: start keyd (static configuration)
  I->>U: start app-wallet.service
  U->>KD: GET /v1/secrets/wallet
  KD->>KD: cgroup identifies app-wallet to wallet
  KD-->>U: 200 (through the flow of Figure 3)
```

## Figure 6: Scheme A release flow (old and new PCR4 side by side, no policy gap)

Each step is one phase of `infra/80-release-update.sh a <new-variant>`: build, upload, approve, refresh, drop, oldcheck. The times in brackets are [measured] from one run. The dashed path to "Rollback" is [inferred] (not tested).

```mermaid
flowchart TD
  b["build: build the new AMI<br/>pcr_measurements.json gives the new PCR4<br/>(KIWI 132 s)"]
  u["upload: dd -> read back sha256 -> snapshot -> register AMI<br/>(534 s)"]
  a["approve: approved list = old PCR4 + new PCR4<br/>EXTRA_PCR4=#lt;old#gt; 70-release-key.sh (4 s)<br/>wait for the policy to take effect (60 s)"]
  r["refresh: new launch template version (6 s)<br/>pin the ASG to the new version number,<br/>terminate the old instance through the ASG<br/>new instance: demo 200 on the serial console"]
  d["drop: approved list keeps only the new PCR4 (3 s)<br/>the new image becomes the prod image"]
  o["oldcheck: start a temporary instance from the old AMI (111 s)<br/>old PCR4 -> 403 kms-denied (2 s)"]
  rb["Rollback: add the old PCR4 back to the list, wait 60 s,<br/>point the launch template to the old AMI, replace the instance again"]
  b --> u --> a --> r --> d --> o
  d -.->|"if a rollback is needed"| rb
```

## Figure 7: Scheme A release and rollback with `lp/10-deploy.sh`

A release rebuilds the AMI and changes the key policy: first the new and the old PCR4 are approved together, then the instances are replaced and the PCR of the new instance is checked, and only then the old value is removed. At no moment does a running image fail to be in the approved list. Rollback before `drop-old` pins the ASG back to the previous launch template version; after `drop-old` the old code goes back under `lp/apps/` and the deployment runs again with a new PCR4 [inferred] (not tested).

```mermaid
flowchart TD
  s{"release or rollback?"}
  n["put the new version into lp/apps/#lt;app#gt;/<br/>(a new application is also added to APPS)"]
  sl["lp/biz/seal.sh when secrets change"]
  d["lp/10-deploy.sh finds that the build inputs changed"]
  bu["build + upload: build the new AMI, get the new PCR4"]
  ap["approve: the key policy approves<br/>new and old PCR4 together"]
  as["asg: new launch template version, the ASG is pinned to it,<br/>instances are replaced one by one"]
  vp["verify-pcr: the PCR of the new instance<br/>equals the build-time value"]
  dr["drop-old: only the new PCR4 stays,<br/>the old AMI is deregistered"]
  rb1["before drop-old: pin the ASG back to the previous<br/>launch template version, replace the instance"]
  rb2["after drop-old: put the old code back into lp/apps/<br/>and run the deployment again (new PCR4)"]
  sm["smoke: the applications on the new instance get their secrets"]
  s -->|release| n --> sl --> d --> bu --> ap --> as --> vp --> dr --> sm
  s -->|rollback| rb1 --> sm
  s -->|rollback| rb2 --> d
```


## Figure 8: Scheme B release and rollback with `lp/biz/release.sh`

A release does not touch the AMI or the key policy: PCR4 stays the same and the signature decides which version may run. A new version is verified locally before it is uploaded, and the manifest is uploaded last; a rollback only points `current.json` back to an already verified older version. When `--check` fails, `current.json` already points to the new version; use `--rollback` to go back.

```mermaid
flowchart TD
  s{"release or rollback?"}
  c1["check that the application is in the application list of the AMI<br/>(a new application must be added to APPS and deployed first)"]
  c2["pack locally, sign with KMS, verify the signature locally<br/>(a version number cannot be reused)"]
  c3["upload tar.gz, then .sig, then manifest"]
  r1["the manifest of the old version exists<br/>and its signature verifies"]
  cj["current.json points to this version"]
  se["--secret: seal into Secrets Manager"]
  ro["--rollout: refresh replaces the instances one by one (default),<br/>or restart restarts the launcher over SSM"]
  la["launcher: verify the signature, check the sha256,<br/>register, start the application"]
  ck["--check: version, running state,<br/>keyd has an allow for this application"]
  s -->|"release (--version)"| c1 --> c2 --> c3 --> cj
  s -->|"rollback (--rollback)"| r1 --> cj
  cj --> se --> ro --> la --> ck
```

