#!/usr/bin/env bash
# Haalt de nieuwste code op voor vehictory_backend + vehictory_frontend, bouwt de
# Docker-images opnieuw, maakt een back-up van de database en herstart de stack
# (postgres + api + frontend). Mislukt de back-up, dan wordt er niets herstart.
#
# Werkt eerst deze deploy-repo zelf bij. Is daar iets gewijzigd, dan stopt het script
# met de melding om het nog een keer te draaien, zodat de nieuwe versie wordt gebruikt.
#
# Verwachte layout (repo's naast elkaar geclonet):
#   vehictory/
#     vehictory_backend/
#     vehictory_frontend/
#     vehictory_deploy/    <- dit script
#
# Gebruik:
#   ./update.sh            update + herstart alles
#   ./update.sh --no-pull   sla 'git pull' over, bouw/herstart alleen opnieuw
#   ./update.sh --no-backup maak vooraf geen back-up van de database
#   ./update.sh --logs      toon na het herstarten ook de laatste logregels

set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$DEPLOY_DIR")"
REPOS=(vehictory_backend vehictory_frontend)

DO_PULL=true
DO_BACKUP=true
SHOW_LOGS=false
for arg in "$@"; do
  case "$arg" in
    --no-pull) DO_PULL=false ;;
    --no-backup) DO_BACKUP=false ;;
    --logs) SHOW_LOGS=true ;;
    *) echo "Onbekende optie: $arg" >&2; exit 1 ;;
  esac
done

if [ ! -f "$DEPLOY_DIR/.env" ]; then
  echo "Fout: $DEPLOY_DIR/.env ontbreekt. Kopieer .env.example naar .env en vul de waarden in." >&2
  exit 1
fi

# Aantal back-ups dat bewaard blijft (BACKUP_KEEP in .env, standaard 14).
BACKUP_DIR="$DEPLOY_DIR/backups"
BACKUP_KEEP="$(grep -E '^BACKUP_KEEP=' "$DEPLOY_DIR/.env" | tail -n 1 | cut -d= -f2 || true)"
BACKUP_KEEP="${BACKUP_KEEP:-14}"
if ! [[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]]; then
  echo "Fout: BACKUP_KEEP in .env moet een getal van 1 of hoger zijn (nu: '$BACKUP_KEEP')." >&2
  exit 1
fi

backup_database() {
  local file tmp
  file="$BACKUP_DIR/vehictory-$(date '+%Y%m%d-%H%M%S').dump"
  tmp="$file.tmp"

  # Een draaiende database niet aanraken; alleen starten als hij uit staat.
  if [ -z "$(docker compose ps -q --status running postgres)" ]; then
    docker compose up -d --wait postgres || return 1
  fi

  # Alleen leesbaar voor de eigenaar: de back-up bevat alle gebruikersgegevens.
  mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || return 1
  # Eerst naar een tijdelijk bestand, zodat een halve back-up nooit voor een echte wordt aangezien.
  if ! (umask 077 && docker compose exec -T postgres \
      sh -c 'exec pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' >"$tmp") ||
    ! docker compose exec -T postgres pg_restore --list <"$tmp" >/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$file" || return 1
  echo "Back-up gemaakt: backups/$(basename "$file") ($(du -h "$file" | cut -f1))"

  # Oudste back-ups opruimen (de datum in de naam bepaalt de volgorde).
  find "$BACKUP_DIR" -maxdepth 1 -type f -name 'vehictory-*.dump' | sort -r |
    tail -n "+$((BACKUP_KEEP + 1))" | xargs -r -d '\n' rm -f --
}

if $DO_PULL; then
  echo "==> Deploy-repo bijwerken..."
  deploy_old="$(git -C "$DEPLOY_DIR" rev-parse HEAD)"
  deploy_branch="$(git -C "$DEPLOY_DIR" rev-parse --abbrev-ref HEAD)"
  if ! git -C "$DEPLOY_DIR" pull --ff-only origin "$deploy_branch"; then
    echo "Waarschuwing: deploy-repo kon niet worden bijgewerkt; ga door met de huidige versie." >&2
  fi
  deploy_new="$(git -C "$DEPLOY_DIR" rev-parse HEAD)"
  if [ "$deploy_old" != "$deploy_new" ]; then
    echo
    echo "De deploy-repo is gewijzigd (${deploy_old:0:7} -> ${deploy_new:0:7}):"
    git -C "$DEPLOY_DIR" --no-pager log --format='  %h %s' "$deploy_old..$deploy_new"
    echo
    echo "LET OP: de update is nog NIET uitgevoerd. Draai ./update.sh nog een keer."
    exit 0
  fi

  echo "==> Nieuwste code ophalen..."
  for repo in "${REPOS[@]}"; do
    repo_dir="$ROOT_DIR/$repo"
    if [ ! -d "$repo_dir/.git" ]; then
      echo "Waarschuwing: $repo_dir is geen git-repo (of bestaat niet), overslaan." >&2
      continue
    fi
    echo "--- $repo ---"
    git -C "$repo_dir" fetch --quiet
    branch="$(git -C "$repo_dir" rev-parse --abbrev-ref HEAD)"
    git -C "$repo_dir" pull --ff-only origin "$branch"
  done
else
  echo "==> --no-pull opgegeven, git pull overgeslagen."
fi

cd "$DEPLOY_DIR"

echo "==> Images bouwen..."
docker compose build

if $DO_BACKUP; then
  echo "==> Back-up van de database maken..."
  if ! backup_database; then
    echo "Fout: back-up mislukt; update afgebroken, de API en frontend zijn niet herstart." >&2
    exit 1
  fi
else
  echo "==> --no-backup opgegeven, back-up overgeslagen."
fi

echo "==> Database-migraties worden automatisch toegepast bij het opstarten van de API (Program.cs: db.Database.Migrate())."

echo "==> Stack herstarten..."
docker compose up -d --remove-orphans

echo "==> Ongebruikte images opruimen..."
docker image prune -f >/dev/null

echo "==> Statuscontrole..."
sleep 3
docker compose ps

API_PORT="$(grep -E '^API_PORT=' .env | cut -d= -f2 || echo 5080)"
API_PORT="${API_PORT:-5080}"
if curl -fsS "http://localhost:${API_PORT}/api/health" >/dev/null 2>&1; then
  echo "API bereikbaar op poort ${API_PORT}."
else
  echo "Waarschuwing: kon API niet bereiken op http://localhost:${API_PORT}/api/health" >&2
fi

if $SHOW_LOGS; then
  docker compose logs --tail=50
fi

echo "==> Klaar."
