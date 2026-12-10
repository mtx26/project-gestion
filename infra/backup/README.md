# Sauvegarde PostgreSQL → OneDrive (chiffrée)

Service `backup` (voir `docker-compose.yml`) : dump `pg_dump` compressé toutes les
`BACKUP_INTERVAL_HOURS` heures, envoyé via `rclone` sur le OneDrive de l'université
à travers un remote `crypt` (fichiers chiffrés côté serveur avant envoi), avec purge
locale et distante après `BACKUP_RETENTION_DAYS` jours.

Destination par défaut : `project-gestion:project-gestion-backups`, soit le dossier
`project-gestion-backups` du remote crypt `project-gestion`, lui-même stocké dans
`onedrive:project-gestion-backups`.

## 1. Générer la config rclone (une seule fois, en local)

Sur ta machine (pas sur le serveur) :

```bash
rclone config
```

Premier remote, le stockage OneDrive :

- `n` (new remote) → nom : `onedrive`
- Storage : `onedrive` (Microsoft OneDrive)
- Laisser `client_id` / `client_secret` vides
- Région : `global`
- Faire le flow OAuth dans le navigateur et se connecter avec le compte de
  l'université (répondre `n` à "Use auto config?" sur une machine sans navigateur)
- Type : `onedrive` (OneDrive Personal or Business), puis choisir le drive du compte

Second remote, la couche de chiffrement :

- `n` (new remote) → nom : `project-gestion`
- Storage : `crypt`
- `remote` : `onedrive:project-gestion-backups`
- `filename_encryption` : `standard`, `directory_name_encryption` : `true`
- Mot de passe et salt (`password`, `password2`) : en générer deux

**Garde ces deux mots de passe en lieu sûr (par exemple Vaultwarden), en dehors
du serveur.** Sans eux, les sauvegardes sont illisibles, même avec l'accès au
OneDrive.

Crée ensuite le dossier de destination et vérifie l'accès :

```bash
rclone mkdir project-gestion:project-gestion-backups
rclone lsd project-gestion:
```

## 2. Convertir la config en variable d'environnement

Le fichier généré (`~/.config/rclone/rclone.conf` sous Linux/Mac,
`%APPDATA%\rclone\rclone.conf` sous Windows) doit être encodé en base64 :

```bash
# Linux / Mac
base64 -w0 ~/.config/rclone/rclone.conf

# Windows (PowerShell)
[Convert]::ToBase64String([IO.File]::ReadAllBytes("$env:APPDATA\rclone\rclone.conf"))
```

Dans Portainer, crée le secret Swarm `rclone_config_b64` et colle le résultat dans son
champ **Secret**. La stack le monte dans le conteneur backup, qui le décode au démarrage.
Ne colle pas cette configuration dans les variables d'environnement de la stack.

## 3. Secrets et variables à définir dans Portainer

Créer les secrets Swarm `db_password` (mot de passe PostgreSQL partagé avec `db` et
`backend`) et `rclone_config_b64` (base64 de l'étape 2).

Les variables ordinaires restent :

| Variable | Exemple | Rôle |
|---|---|---|
| `RCLONE_REMOTE` | `project-gestion:project-gestion-backups` | remote:chemin cible (`GDRIVE_REMOTE`, ancien nom, est encore accepté) |
| `BACKUP_INTERVAL_HOURS` | `24` | fréquence des sauvegardes |
| `BACKUP_RETENTION_DAYS` | `14` | purge locale + distante |
| `BACKUP_RETRIES` | `5` | tentatives de `pg_dump` si la base est injoignable |
| `BACKUP_RETRY_DELAY_SECONDS` | `60` | pause entre deux tentatives |

Si `pg_dump` échoue à chaque tentative (ou si l'envoi échoue), la
sauvegarde s'arrête en erreur (`[backup] FAILED`), le fichier partiel est
supprimé et aucune purge n'a lieu, ni en local ni sur OneDrive.

L'image `ghcr.io/mtx26/project-gestion-backup` se build automatiquement (voir
`.github/workflows/build-backup.yml`) dès qu'un push sur `main` touche
`infra/backup/**`. Une fois pushé sur `main`, redéployer le stack Portainer
(`docker compose pull backup && docker compose up -d backup` ou via l'UI) : le
service tourne en continu (dump → upload → purge → sleep).

## Vérifier / restaurer

```bash
# lister les sauvegardes (noms déchiffrés)
rclone ls project-gestion:project-gestion-backups

# télécharger et restaurer
rclone copy project-gestion:project-gestion-backups/project_gestion-XXXX.sql.gz .
gunzip -c project_gestion-XXXX.sql.gz | docker exec -i <container_db> psql -U project_gestion -d project_gestion
```

## Notes

- Le token OAuth généré par `rclone config` se rafraîchit automatiquement tant
  que le conteneur a accès réseau ; pas besoin de ré-autoriser périodiquement.
- Pour forcer un backup immédiat sans attendre l'intervalle :
  `docker exec <container_backup> /usr/local/bin/backup.sh --once` (code de
  sortie non nul en cas d'échec).
