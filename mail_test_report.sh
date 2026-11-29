#!/bin/bash
#
# mail_test_report.sh — Teste les ports TLS du serveur (openssl s_client),
# envoie un mail de test via swaks (plusieurs ports/méthodes d'authentification),
# le relit via IMAPS avec curl, puis produit un rapport.
#
# Les identifiants sont extraits de la ligne 71 de 01_add_user.sh et les ports
# publiés depuis compose.yml.
#
# Variables d'environnement optionnelles :
#   ADD_USER_FILE : chemin de 01_add_user.sh
#                   (défaut: <repo>/01_add_user.sh)
#   COMPOSE_FILE  : chemin de compose.yml
#                   (défaut: <repo>/compose.yml)
#   SMTP_HOST     : hôte contacté pour SMTP (défaut: localhost)
#   IMAP_HOST     : hôte contacté pour IMAP (défaut: localhost)
#   RAPPORT       : chemin du fichier de rapport (défaut: ./rapport_mail.txt)
#
# Utilisation :
#   ./mail_test_report.sh

set -uo pipefail

REPO_DIR="${REPO_DIR:-/mnt/DOCS/Working_Directory/docker-mailserver}"
ADD_USER_FILE="${ADD_USER_FILE:-${REPO_DIR}/01_add_user.sh}"
COMPOSE_FILE="${COMPOSE_FILE:-${REPO_DIR}/compose.yml}"
SMTP_HOST="${SMTP_HOST:-localhost}"
IMAP_HOST="${IMAP_HOST:-localhost}"
RAPPORT="${RAPPORT:-rapport_mail.txt}"

# ---------------------------------------------------------------------------
# Extraction des identifiants depuis la ligne 71 de 01_add_user.sh :
#   docker compose ... setup email update <LOGIN> <PASSWORD>
# ---------------------------------------------------------------------------
extraire_identifiants() {
  local LIGNE_71 LOGIN PASSWORD
  LIGNE_71=$(sed -n '71p' "$ADD_USER_FILE")
  # Deux derniers champs de la ligne = login et mot de passe
  PASSWORD=$(awk '{print $NF}' <<<"$LIGNE_71")
  LOGIN=$(awk '{print $(NF-1)}' <<<"$LIGNE_71")

  if [[ -z "$LOGIN" || -z "$PASSWORD" || "$LOGIN" != *@* ]]; then
    echo "ERREUR: impossible d'extraire login/mot de passe de la ligne 71 de ${ADD_USER_FILE}: '${LIGNE_71}'" >&2
    exit 1
  fi
  echo "$LOGIN"; echo "$PASSWORD"
}

# ---------------------------------------------------------------------------
# Extraction des ports publiés (côté hôte) depuis compose.yml.
# Retourne le port hôte pour un port conteneur donné (ex: 587 -> 588).
# ---------------------------------------------------------------------------
port_hote() {
  local PORT_CONTENEUR="$1"
  grep -E "\"[0-9]+:${PORT_CONTENEUR}\"" "$COMPOSE_FILE" \
    | head -n 1 | grep -oE '"[0-9]+' | tr -d '"'
}

# ---------------------------------------------------------------------------
# Test TLS d'un port via openssl s_client
#   $1 = port hôte, $2 = service (smtp|imap), $3 = mode TLS
#       (tls-direct = SMTPS/IMAPS, starttls = STARTTLS)
# ---------------------------------------------------------------------------
RESULTATS_TLS=()
NB_TLS_OK=0
NB_TLS_KO=0

tester_tls() {
  local PORT="$1" SERVICE="$2" MODE_TLS="$3"
  local ARGS=(-connect "${SMTP_HOST}:${PORT}" -crlf)
  local RES STATUT DETAIL

  if [[ "$MODE_TLS" == "starttls" ]]; then
    ARGS+=(-starttls "$SERVICE")
  fi

  RES=$(echo | openssl s_client "${ARGS[@]}" 2>&1)

  if grep -qE 'New, (TLS|SSL)|Cipher is|Protocol[ :] +TLS' <<<"$RES"; then
    STATUT="OK"
    local VERSION CIPHER SUBJECT
    VERSION=$(grep -m1 -oE 'TLSv[0-9.]+|SSLv[0-9.]+' <<<"$RES" | head -n 1)
    CIPHER=$(grep -m1 -oE 'Cipher is .*' <<<"$RES" | cut -c1-40)
    SUBJECT=$(grep -m1 'subject=' <<<"$RES" | sed 's/^ *//' | cut -c1-60)
    DETAIL="${VERSION:-?} | ${CIPHER:-cipher?}${SUBJECT:+ | ${SUBJECT}}"
    NB_TLS_OK=$((NB_TLS_OK + 1))
  else
    STATUT="ECHEC"
    DETAIL=$(grep -iE 'alert|handshake failure|no peer certificate|Connection refused|timeout|error' <<<"$RES" | tail -n 1 | cut -c1-100)
    NB_TLS_KO=$((NB_TLS_KO + 1))
  fi

  RESULTATS_TLS+=("${PORT}|${SERVICE}|${MODE_TLS}|${STATUT}|${DETAIL:-$RES}")
}

# ---------------------------------------------------------------------------
# Envoi d'un mail de test via swaks
#   $1 = port, $2 = méthode d'auth (LOGIN ou SCRAM-SHA-256), $3 = mode TLS
# ---------------------------------------------------------------------------
RESULTATS_ENVOI=()
NB_ENVOIS_OK=0
NB_ENVOIS_KO=0
TO=""
HPASS=""

envoyer_mail() {
  local PORT="$1" AUTH="$2" MODE_TLS="$3" SUJET="$4"
  local ARGS=()
  local DEBUT FIN DUREE STATUT DETAIL

  if [[ "$MODE_TLS" == "tls-on-connect" ]]; then
    ARGS=(--tls-on-connect)
  else
    ARGS=(--tls)
  fi

  DEBUT=$(date +%s%3N)
  local SORTIE
  SORTIE=$(swaks --to "$TO" --from "$TO" \
                  --server "${SMTP_HOST}:${PORT}" \
                  --auth "$AUTH" --auth-user "$TO" --auth-password "$HPASS" \
                  --header "Subject: ${SUJET}" \
                  --body "Mail de test envoye le $(date '+%Y-%m-%d a %H:%M:%S')." \
                  "${ARGS[@]}" 2>&1)
  local CODE=$?
  FIN=$(date +%s%3N)
  DUREE=$((FIN - DEBUT))

  if [[ $CODE -eq 0 ]] && grep -q '250 2\.0\.0 Ok: queued as' <<<"$SORTIE"; then
    STATUT="OK"
    DETAIL=$(grep -E '<~? ?250 2\.0\.0 Ok: queued as' <<<"$SORTIE" | tail -n 1 | tr -d '\r' | cut -c1-120)
    NB_ENVOIS_OK=$((NB_ENVOIS_OK + 1))
  else
    STATUT="ECHEC (code ${CODE})"
    DETAIL=$(grep -E '[45][0-9][0-9] |error|Error|ERROR' <<<"$SORTIE" | tail -n 1 | tr -d '\r' | cut -c1-120)
    NB_ENVOIS_KO=$((NB_ENVOIS_KO + 1))
  fi

  RESULTATS_ENVOI+=("${PORT}|${AUTH}|${MODE_TLS}|${STATUT}|${DETAIL:-$SORTIE}|${DUREE}")
}

# ---------------------------------------------------------------------------
# Lecture du mail via IMAPS avec curl
# ---------------------------------------------------------------------------
lire_mail() {
  local PORT_IMAPS="$1" SUJET="$2"
  # Le chemin IMAP est relatif au compte authentifié (--user).
  # Sans -X/;UID=, curl envoie LIST (liste des boîtes), pas les messages :
  # on envoie donc explicitement un FETCH des en-têtes de sujet via -X.
  local BASE="imaps://${IMAP_HOST}:${PORT_IMAPS}"
  local LISTE UID_CIBLE SORTIE

  if ! LISTE=$(curl -sk --user "${TO}:${HPASS}" "${BASE}/INBOX" \
                 -X 'FETCH 1:* (UID BODY.PEEK[HEADER.FIELDS (SUBJECT)])' 2>&1); then
    echo "ECHEC: connexion IMAP impossible: ${LISTE}"
    return 1
  fi

  local NB_MSG
  NB_MSG=$(grep -oE '\* [0-9]+ EXISTS' <<<"$LISTE" | grep -oE '[0-9]+' | head -n 1)
  [[ -z "$NB_MSG" ]] && NB_MSG=$(grep -c 'FETCH (UID' <<<"$LISTE" || true)

  # UID du message dont le sujet correspond au mail de test
  UID_CIBLE=$(awk -v sujet="$SUJET" '
    /FETCH \(UID/ { if (match($0, /UID [0-9]+/)) uid = substr($0, RSTART + 4, RLENGTH - 4) }
    index($0, "Subject:") && index($0, sujet) && uid != "" { print uid }
  ' <<<"$LISTE" | tail -n 1)

  if [[ -z "${UID_CIBLE}" ]]; then
    if [[ "${NB_MSG:-0}" -eq 0 ]]; then
      echo "ECHEC: aucun message dans la boîte INBOX"
    else
      echo "ATTENTION: ${NB_MSG} message(s) dans INBOX, mais le sujet '${SUJET}' n'a PAS été trouvé"
    fi
    return 1
  fi

  # Récupère le message complet (SELECT INBOX + FETCH <UID> via ;UID=)
  if ! SORTIE=$(curl -sk --user "${TO}:${HPASS}" "${BASE}/INBOX;UID=${UID_CIBLE}" 2>&1); then
    echo "ECHEC: impossible de récupérer le message UID=${UID_CIBLE}: ${SORTIE}"
    return 1
  fi

  if grep -q "${SUJET}" <<<"$SORTIE"; then
    local TAILLE
    TAILLE=$(wc -c <<<"$SORTIE")
    echo "OK: ${NB_MSG} message(s) dans INBOX, message UID=${UID_CIBLE} lu (sujet trouvé), ${TAILLE} octets"
    return 0
  fi
  echo "ATTENTION: message UID=${UID_CIBLE} lu mais le sujet '${SUJET}' n'y figure pas"
  return 1
}

# ---------------------------------------------------------------------------
# Génération du rapport
# ---------------------------------------------------------------------------
generer_rapport() {
  local PORT_25 PORT_143 PORT_587 PORT_465 PORT_993
  PORT_25=$(port_hote 25)
  PORT_143=$(port_hote 143)
  PORT_587=$(port_hote 587)
  PORT_465=$(port_hote 465)
  PORT_993=$(port_hote 993)

  local LECTURE_STATUT="ECHEC"
  local LECTURE_DETAIL
  LECTURE_DETAIL=$(lire_mail "$PORT_993" "$SUJET") && LECTURE_STATUT="OK"

  {
    echo "=============================================================="
    echo " RAPPORT DE TEST MAIL — $(date '+%Y-%m-%d %H:%M:%S')"
    echo "=============================================================="
    echo
    echo "-- Paramètres ------------------------------------------------"
    echo "  Identifiants extraits de : ${ADD_USER_FILE} (ligne 71)"
    echo "  Login (TO/expéditeur)    : ${TO}"
    echo "  Mot de passe             : ${HPASS}"
    echo "  Ports extraits de        : ${COMPOSE_FILE}"
    echo "  Hôte testé               : ${SMTP_HOST} (SMTP) / ${IMAP_HOST} (IMAP)"
    echo "  Sujet du test            : ${SUJET}"
    echo
    echo "-- Tests TLS (openssl s_client) -------------------------------"
    printf "  %-6s %-8s %-10s %-6s %s\n" "PORT" "SERVICE" "MODE TLS" "STATUT" "DÉTAIL (version | cipher | certificat)"
    for R in "${RESULTATS_TLS[@]}"; do
      IFS='|' read -r PORT SERVICE MODE_TLS STATUT DETAIL <<<"$R"
      printf "  %-6s %-8s %-10s %-6s %s\n" "$PORT" "$SERVICE" "$MODE_TLS" "$STATUT" "$DETAIL"
    done
    echo
    echo "  Bilan TLS : ${NB_TLS_OK} OK / ${NB_TLS_KO} en échec sur ${#RESULTATS_TLS[@]} ports"
    echo
    echo "-- Résultats des envois (swaks) -------------------------------"
    printf "  %-6s %-15s %-16s %-14s %-8s %s\n" "PORT" "AUTH" "TLS" "STATUT" "DUREE" "DÉTAIL"
    for R in "${RESULTATS_ENVOI[@]}"; do
      IFS='|' read -r PORT AUTH MODE_TLS STATUT DETAIL DUREE <<<"$R"
      printf "  %-6s %-15s %-16s %-14s %-8s %s\n" "$PORT" "$AUTH" "$MODE_TLS" "$STATUT" "${DUREE}ms" "$DETAIL"
    done
    echo
    echo "  Bilan envois : ${NB_ENVOIS_OK} OK / ${NB_ENVOIS_KO} en échec sur ${#RESULTATS_ENVOI[@]} tentatives"
    echo
    echo "-- Résultat de la lecture (curl IMAPS:${PORT_993}) ------------"
    echo "  Statut : ${LECTURE_STATUT}"
    echo "  Détail : ${LECTURE_DETAIL}"
    echo
    echo "-- Conclusion -------------------------------------------------"
    if [[ ${NB_TLS_KO} -eq 0 && ${NB_ENVOIS_KO} -eq 0 && "$LECTURE_STATUT" == "OK" ]]; then
      echo "  SUCCÈS : TLS OK sur tous les ports, tous les envois ont abouti et le mail de test a été lu en IMAP."
    elif [[ ${NB_ENVOIS_OK} -gt 0 && "$LECTURE_STATUT" == "OK" ]]; then
      echo "  PARTIEL : le mail de test est lisible en IMAP, mais des ports TLS ou des envois ont échoué (voir ci-dessus)."
    else
      echo "  ÉCHEC : aucun couple envoi/lecture n'a été entièrement validé (voir détails ci-dessus)."
    fi
    echo "=============================================================="
  } | tee "$RAPPORT"

  if [[ ${NB_ENVOIS_OK} -gt 0 && "$LECTURE_STATUT" == "OK" ]]; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Programme principal
# ---------------------------------------------------------------------------
main() {
  local IDS
  IDS=$(extraire_identifiants)
  TO=$(sed -n '1p' <<<"$IDS")
  HPASS=$(sed -n '2p' <<<"$IDS")

  local PORT_25 PORT_143 PORT_587 PORT_465 PORT_993
  PORT_25=$(port_hote 25)
  PORT_143=$(port_hote 143)
  PORT_587=$(port_hote 587)
  PORT_465=$(port_hote 465)
  PORT_993=$(port_hote 993)
  if [[ -z "$PORT_587" || -z "$PORT_465" || -z "$PORT_993" ]]; then
    echo "ERREUR: ports 587/465/993 introuvables dans ${COMPOSE_FILE}" >&2
    exit 1
  fi

  SUJET="Test DMS $(date '+%Y-%m-%d %H:%M:%S')"

  echo "Test TLS des ports (openssl s_client)..."
  [[ -n "$PORT_25"  ]] && tester_tls "$PORT_25"  smtp starttls
  [[ -n "$PORT_143" ]] && tester_tls "$PORT_143" imap starttls
  tester_tls "$PORT_465" smtp tls-direct
  tester_tls "$PORT_587" smtp starttls
  tester_tls "$PORT_993" imap tls-direct

  echo "Envoi des mails de test vers ${TO} (sujet: ${SUJET})..."
  envoyer_mail "$PORT_587" LOGIN tls            "$SUJET"
  envoyer_mail "$PORT_465" LOGIN tls-on-connect "$SUJET"

  echo "Lecture du mail via IMAP et génération du rapport..."
  generer_rapport
}

main
