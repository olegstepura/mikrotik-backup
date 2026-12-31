# MikroTik Backup Bot (Docker)

A lightweight, high-security "Pull" backup system for MikroTik devices. Seamlessly supports both RouterOS v6 and v7.

## 💡 The Concept
* **Pull-based**: The server initiates the connection, keeping the routers secure from pushing malicious payloads.
* **Modern Key-Based Auth**: Uses Ed25519 SSH keys (plus an optional RSA key for RouterOS 6) with strict Trust-On-First-Use (TOFU) host verification.
* **Double Secure**: Binary `.backup` files are secured natively on the router with a temporary, random password before download.
* **Encrypted at Rest**: Both the `.backup` and plaintext `.rsc` config are combined into an AES-256 encrypted 7-Zip archive.

## 🚀 Setup Instructions

### 1. Initialization
Create a `.env` file in the same directory as your `docker-compose.yml` and define your variables:

```env
BACKUP_USER=backup
MIKROTIK_IPS=192.168.88.1 10.0.0.5 172.16.0.1
```

Store your 7-Zip encryption password in a separate file (see [Docker Secrets Support](#-docker-secrets-support)):

```bash
echo "YourSuperSecureGlobal7zPassword" > backup_password.txt
```

Then run:

`docker-compose up`

**Check the logs:** The container will generate a new SSH key and print a pre-formatted MikroTik command to your terminal. **(Note: Host keys are automatically trusted and pinned on the first successful connection).**

### 2. MikroTik Configuration (Line-by-Line)
Copy the commands from the terminal logs and paste them into your MikroTik Terminal **line by line**. 

When you run the second command, the router will securely prompt you to create a password for the new backup user.

```routeros
/user group add name=backup-group policy=ssh,read,write,ftp,sensitive,test,password,policy;
/user add name=backup group=backup-group comment="Backup Bot";
/user ssh-keys add user=backup key="ssh-ed25519 AAAA...";
```

**No files to upload, no dragging and dropping.** The key is injected directly into the router's configuration.

#### RouterOS 6

RouterOS 6 does not accept Ed25519 user keys. It needs an RSA key and a few different commands.

Update the router to the latest 6.49.x first. An older version may have only an `ssh-rsa` (SHA-1) host key, which the SSH client in the container refuses with `no matching host key type found`.

> ⚠️ Set the password explicitly. If the `backup` user has an empty password, RouterOS 6 lets anyone log in as `backup` over SSH with no key and no password. The backups still work, and only a `SECURITY` warning in the log shows the problem.

1. Create the RSA key next to the Ed25519 one and print its public part:

   ```bash
   docker-compose run --rm mikrotik-backup ssh-keygen -t rsa -b 4096 -N "" -f /ssh/id_rsa
   docker-compose run --rm mikrotik-backup cat /ssh/id_rsa.pub
   ```

   If `/ssh/id_rsa` exists, every run offers it after the Ed25519 key, so one container can back up RouterOS 6 and 7 routers.

2. Save the public key as `id_rsa.pub` and upload it to the router (WinBox: **Files**).

3. Create the user with a long random password and import the key. Use only letters and digits in the password (for example from `openssl rand -hex 24`): `$`, `"` and `\` have a special meaning inside RouterOS quotes, so the router could store a different password.

   ```routeros
   /user group add name=backup-group policy=ssh,read,write,ftp,sensitive,test,password,policy;
   /user add name=backup group=backup-group comment="Backup Bot" password="<long random password>";
   /user ssh-keys import user=backup public-key-file=id_rsa.pub;
   ```

   If the `backup` user already exists, do not add it again. Import the key, then set the password:

   ```routeros
   /user ssh-keys import user=backup public-key-file=id_rsa.pub;
   /user set backup password="<long random password>";
   ```

4. Check that a login without a key is refused:

   ```bash
   docker-compose run --rm -e SSH_ASKPASS=/bin/true -e SSH_ASKPASS_REQUIRE=force mikrotik-backup \
     ssh -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 \
     -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/ssh/known_hosts \
     backup@192.168.88.1 "/system identity print"
   ```

   The two `SSH_ASKPASS` variables answer a password prompt with an empty password. The last line must contain `Permission denied`. If the command prints the router's name, the password is empty. Any other error (timeout, host key) means that the check did not get as far as the login.

   Every backup run repeats this check on all routers, RouterOS 7 included. If a router lets the user in without a key, the log shows a `SECURITY` warning, but the run does not fail. On a router that refuses, the check can leave one failed login per run in the router's log.

RouterOS 6 does not announce support for SHA-2 signatures, so the script allows the older `ssh-rsa` (SHA-1) signature for the login when the RSA key exists. Routers that announce SHA-2 still use it.

### 3. Verification
Run the container again to perform the first backup:

```bash
docker-compose up
```

Check the `./archives` folder for your encrypted `.7z` files.

## 📦 Extracting Archives
Use a temporary Docker container to easily unpack your archives without needing to install `7zip` on your host machine. 

Run this command from the directory containing your `.env` file, replacing the path at the very end with your actual archive name (running without backup name will list all backups):

```bash
docker-compose run --rm mikrotik-backup /app/extract.sh 192.168.88.1/bkp_2026-01-01_00-00-59.7z
```

This creates a neatly organized folder right next to your archive containing:
1. Your `.rsc` plaintext config.
2. Your `.backup` binary file.
3. A `_router_pass.txt` file containing the temporary password required to restore the `.backup` file to the router.

## ♻️ Rotation & Retention
The script manages disk space using a GFS (Grandfather-Father-Son) policy per IP folder:
* **KEEP_LAST_N**: Keeps the last **7** backups (default).
* **KEEP_MONTHS**: Keeps **1** backup per month for **6** months (default).
* Older files are automatically purged during every run.

## ⏰ Automation (Built-in Scheduling)

You do not need host-level crontabs! The container has a built-in lightweight scheduler (Supercronic). 

To run the container continuously in the background and trigger backups automatically, simply add the `CRON_SCHEDULE` environment variable to your `.env` file (e.g., run every night at 3:00 AM):

```env
CRON_SCHEDULE=0 3 * * *
```

Then, ensure your `docker-compose.yml` has `restart: unless-stopped` and bring it up in detached mode:

```bash
docker-compose up -d
```

*(If `CRON_SCHEDULE` is omitted, the container will run exactly once and exit, allowing you to manually trigger it or use external orchestration).*

### ⚡ Immediate Run / Testing
If you are running the container as a daemon with a cron schedule, you can force it to run immediately upon startup before the cron scheduler takes over. Add this to your `.env` file:

```env
RUN_ON_STARTUP=true
```

Alternatively, you can trigger a backup on-demand inside an already running background container at any time:

```bash
docker exec -it mt-backup-runner /app/backup.sh
```

### 🚨 Error Monitoring with Sentry
If you are running the container in daemon mode (using `CRON_SCHEDULE`), you can automatically report backup script failures directly to Sentry. 

Store your DSN in a secret file (recommended) or add it directly to your `.env` file:

```bash
echo "https://yourPublicKey@o0.ingest.sentry.io/0" > sentry_dsn.txt
```

Then uncomment the corresponding lines in `docker-compose.yml` (see [Docker Secrets Support](#-docker-secrets-support)).

*(Optional: You can also define `SENTRY_ENVIRONMENT` and `SENTRY_RELEASE` for deeper context).*

Supercronic reports only the runs it starts. The `RUN_ON_STARTUP` run happens before Supercronic, so its failure reaches the log and Healthchecks, but not Sentry.

### ❗ Exit Code
`backup.sh` exits with **1** when any router fails, after trying all of them: no SSH connection (a changed host key, a removed key), no backup file, or only half of it (the `.backup` or the `.rsc` missing; what arrived is still kept as `bkp_<date>_partial.7z`, outside the retention, the newest `KEEP_LAST_N` of them, at least one). A failed download (scp error) discards what arrived, since a file may be cut off. A missing password or empty `MIKROTIK_IPS` also exits 1. That is what makes Supercronic log a scheduled job as failed and report it to Sentry. The SSH error is printed, so the log shows why.

If a router was reset or upgraded and its host key changed, the log shows `Host key verification failed.`. Check the new fingerprint on the router, then remove the old entry: `docker exec mt-backup-runner ssh-keygen -R <IP> -f /ssh/known_hosts`. The next run pins the new key.

### 💓 Healthchecks Ping
Sentry only hears about runs that fail. To also notice runs that never happen (container stopped, host down), set a [Healthchecks](https://healthchecks.io) ping URL, ideally as a secret file:

```bash
echo "https://hc-ping.com/your-check-uuid" > hc_ping_url.txt
```

Every run pings `/start`, then the plain URL on success or `/fail` on any failure, with a one-line summary as the body. A slug URL with a query string (`https://hc-ping.com/<ping-key>/<slug>?create=1`) works too: the suffix goes before the `?`. A failed ping is reported in the log but never fails the backup. The URL is never printed. If `HC_PING_URL_FILE` points to a missing or unreadable file, the log says so on start and on every run.


## 🔐 Docker Secrets Support

Sensitive variables support a `_FILE` variant for [Docker Compose secrets](https://docs.docker.com/compose/how-tos/use-secrets/). Instead of passing the value directly as an environment variable, point to a file containing the secret. The entrypoint reads the file and exports its contents as the standard variable automatically.

| Standard Variable  | File Variant           |
|--------------------|------------------------|
| `BACKUP_PASSWORD`  | `BACKUP_PASSWORD_FILE` |
| `SENTRY_DSN`       | `SENTRY_DSN_FILE`      |
| `HC_PING_URL`      | `HC_PING_URL_FILE`     |

This approach keeps secrets out of environment variables, shell history, and `docker inspect` output. It works with both Docker Compose file-based secrets and Docker Swarm external secrets.

If both the standard variable and the `_FILE` variant are defined, the `_FILE` variant takes precedence.

## 🔒 Security Summary
* **SSH Keys & TOFU**: No login passwords stored or sent over the network. Strict Host Key Checking (`accept-new`) prevents Man-in-the-Middle (MitM) attacks.
* **Restricted User**: The `backup` user belongs to a custom group tailored for backup operations.
* **On-Disk Router Security**: Binary backups are never left unencrypted on the router's flash storage.
* **7z Encryption**: All backups are locked in AES-256 archives with hidden filenames (`-mhe=on`).
* **Secrets Management**: Configuration is loaded securely via a `.env` file or Docker secrets (`_FILE` variants), keeping plaintext passwords out of version control and process lists.
