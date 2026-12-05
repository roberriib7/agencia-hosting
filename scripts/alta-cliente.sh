#!/usr/bin/env bash
# =============================================================================
#  alta-cliente.sh  -  Alta automática de un cliente de alojamiento web
#  Agencia Ribelles (agenciaribelles.lan)
#
#  Uso:   sudo alta-cliente.sh <nombre>
#
#  Crea, en este orden (y lo deshace todo si algo falla):
#    1. Entrada LDAP  uid=<nombre>,ou=clientes  (inetOrgPerson + posixAccount)
#    2. Carpeta       /srv/hosting/<nombre>/public_html  con página inicial
#    3. Registro DNS  <nombre> CNAME srv  (serial actualizado, zona validada)
#    4. Sitio Apache  <nombre>.agenciaribelles.lan
#
#  La contraseña del administrador LDAP se pide por teclado: NO está en el script.
# =============================================================================

set -u
set -o pipefail

# ----------------------------- Configuración ---------------------------------
DOMINIO="agenciaribelles.lan"
BASE_DN="dc=agenciaribelles,dc=lan"
OU_CLIENTES="ou=clientes,${BASE_DN}"
ADMIN_DN="cn=admin,${BASE_DN}"
LDAP_URI="ldap://127.0.0.1"
GID_CLIENTES=5000
UID_MINIMO=10001

HOSTING_DIR="/srv/hosting"
ZONA="/etc/bind/zonas/db.${DOMINIO}"
ZONA_BACKUP="${ZONA}.bak"
APACHE_SITES="/etc/apache2/sites-available"

# Nombres que no se pueden usar porque ya existen en la zona o son de sistema
RESERVADOS="srv ns1 ftp www mail admin root ldap dns proftpd apache localhost"

# ------------------------- Estado para deshacer ------------------------------
HECHO_LDAP=0
HECHO_CARPETA=0
HECHO_DNS=0
HECHO_APACHE=0
TMPDIR_SCRIPT=""

# ------------------------------ Utilidades -----------------------------------
info()  { echo "[+] $*"; }
aviso() { echo "[!] $*" >&2; }

limpiar_temporales() {
    # Borra los ficheros temporales (incluida la contraseña de admin)
    [ -n "$TMPDIR_SCRIPT" ] && rm -rf "$TMPDIR_SCRIPT"
}
trap limpiar_temporales EXIT

deshacer() {
    # Revierte, en orden inverso, todo lo que se haya creado
    aviso "Deshaciendo los cambios para no dejar restos..."
    if [ "$HECHO_APACHE" -eq 1 ]; then
        a2dissite -q "${NOMBRE}.${DOMINIO}.conf" >/dev/null 2>&1
        rm -f "${APACHE_SITES}/${NOMBRE}.${DOMINIO}.conf"
        systemctl reload apache2 >/dev/null 2>&1
        aviso "  - Sitio de Apache eliminado"
    fi
    if [ "$HECHO_DNS" -eq 1 ]; then
        cp -p "$ZONA_BACKUP" "$ZONA"
        systemctl reload named >/dev/null 2>&1
        aviso "  - Zona DNS restaurada"
    fi
    if [ "$HECHO_CARPETA" -eq 1 ]; then
        rm -rf "${HOSTING_DIR:?}/${NOMBRE}"
        aviso "  - Carpeta eliminada"
    fi
    if [ "$HECHO_LDAP" -eq 1 ]; then
        ldapdelete -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" \
            "uid=${NOMBRE},${OU_CLIENTES}" >/dev/null 2>&1
        aviso "  - Entrada LDAP eliminada"
    fi
}

error() {
    # Muestra el error, deshace lo hecho y termina
    aviso "ERROR: $*"
    deshacer
    exit 1
}

rechazar() {
    # Error antes de haber cambiado nada: no hay nada que deshacer
    aviso "RECHAZADO: $*"
    exit 1
}

# ------------------------------ Comprobaciones -------------------------------
[ "$(id -u)" -eq 0 ] || rechazar "hay que ejecutarlo como root (sudo $0 <nombre>)"
[ $# -eq 1 ] || rechazar "uso: $0 <nombre>"

NOMBRE="$1"

# 1) Validar el nombre: minúsculas, números y guiones; 3-16 caracteres;
#    empieza por letra y no termina en guion (válido como usuario y como nombre DNS)
if ! [[ "$NOMBRE" =~ ^[a-z][a-z0-9-]{1,14}[a-z0-9]$ ]]; then
    rechazar "nombre '$NOMBRE' no válido (3-16 caracteres: minúsculas, números y '-', empezando por letra)"
fi
for r in $RESERVADOS; do
    [ "$NOMBRE" = "$r" ] && rechazar "'$NOMBRE' es un nombre reservado"
done

# 2) Comprobar que no existe nada local con ese nombre
[ -e "${HOSTING_DIR}/${NOMBRE}" ] && rechazar "ya existe la carpeta ${HOSTING_DIR}/${NOMBRE}"
[ -e "${APACHE_SITES}/${NOMBRE}.${DOMINIO}.conf" ] && rechazar "ya existe el sitio de Apache de '$NOMBRE'"
grep -qE "^${NOMBRE}[[:space:]]" "$ZONA" && rechazar "ya existe el registro DNS '$NOMBRE'"

# Un solo alta a la vez (evita dos UID iguales si se lanzan dos altas juntas)
exec 9>/run/alta-cliente.lock
flock -n 9 || rechazar "ya hay otra alta en curso"

# 3) Pedir la contraseña del administrador LDAP (no se guarda en el script)
TMPDIR_SCRIPT="$(mktemp -d)"
chmod 700 "$TMPDIR_SCRIPT"
PWFILE="${TMPDIR_SCRIPT}/admin.pw"
NEWPWFILE="${TMPDIR_SCRIPT}/cliente.pw"

read -r -s -p "Contraseña del administrador LDAP (${ADMIN_DN}): " ADMIN_PW; echo
# umask 077: los ficheros de contraseña solo los puede leer root (600)
( umask 077; printf '%s' "$ADMIN_PW" > "$PWFILE" )
unset ADMIN_PW
ldapwhoami -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" >/dev/null 2>&1 \
    || rechazar "contraseña de administrador LDAP incorrecta"

# 4) Comprobar que el cliente no existe en LDAP
if ldapsearch -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" -b "$OU_CLIENTES" \
       -LLL "(uid=${NOMBRE})" dn | grep -q '^dn:'; then
    rechazar "el cliente '$NOMBRE' ya existe en LDAP"
fi

# 5) Calcular el siguiente UID libre (el mayor uidNumber + 1, mínimo 10001)
ULTIMO_UID=$(ldapsearch -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" -b "$OU_CLIENTES" \
                 -LLL "(objectClass=posixAccount)" uidNumber \
             | awk '/^uidNumber:/ {print $2}' | sort -n | tail -1)
if [ -z "$ULTIMO_UID" ] || [ "$ULTIMO_UID" -lt "$UID_MINIMO" ]; then
    NUEVO_UID=$UID_MINIMO
else
    NUEVO_UID=$((ULTIMO_UID + 1))
fi

# 6) Generar una contraseña aleatoria de 12 caracteres
PASS_CLIENTE=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 12)
( umask 077; printf '%s' "$PASS_CLIENTE" > "$NEWPWFILE" )

info "Alta del cliente '$NOMBRE' (UID $NUEVO_UID, GID $GID_CLIENTES)"

# ------------------------------ 1. LDAP --------------------------------------
ldapadd -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" >/dev/null <<EOF || error "no se pudo crear la entrada LDAP"
dn: uid=${NOMBRE},${OU_CLIENTES}
objectClass: inetOrgPerson
objectClass: posixAccount
uid: ${NOMBRE}
cn: ${NOMBRE}
sn: ${NOMBRE}
mail: ${NOMBRE}@${DOMINIO}
uidNumber: ${NUEVO_UID}
gidNumber: ${GID_CLIENTES}
homeDirectory: ${HOSTING_DIR}/${NOMBRE}
loginShell: /usr/sbin/nologin
userPassword: {CRYPT}x
EOF
HECHO_LDAP=1

ldappasswd -x -H "$LDAP_URI" -D "$ADMIN_DN" -y "$PWFILE" -T "$NEWPWFILE" \
    "uid=${NOMBRE},${OU_CLIENTES}" >/dev/null || error "no se pudo asignar la contraseña"
info "Entrada LDAP creada: uid=${NOMBRE},${OU_CLIENTES}"

# ------------------------------ 2. Carpeta -----------------------------------
mkdir -p "${HOSTING_DIR}/${NOMBRE}/public_html" || error "no se pudo crear la carpeta"
HECHO_CARPETA=1
cat > "${HOSTING_DIR}/${NOMBRE}/public_html/index.html" <<EOF || error "no se pudo crear la página inicial"
<!DOCTYPE html>
<html lang="es">
<head><meta charset="utf-8"><title>${NOMBRE}.${DOMINIO}</title></head>
<body>
  <h1>Bienvenido a ${NOMBRE}.${DOMINIO}</h1>
  <p>Web alojada por Agencia Ribelles. Publica tu contenido por FTPS en ftp.${DOMINIO}.</p>
</body>
</html>
EOF
# chown con números: el usuario solo existe en LDAP, no en /etc/passwd
chown -R "${NUEVO_UID}:${GID_CLIENTES}" "${HOSTING_DIR}/${NOMBRE}" || error "chown falló"
chmod 711 "${HOSTING_DIR}/${NOMBRE}"
chmod 755 "${HOSTING_DIR}/${NOMBRE}/public_html"
chmod 644 "${HOSTING_DIR}/${NOMBRE}/public_html/index.html"
info "Carpeta creada: ${HOSTING_DIR}/${NOMBRE}/public_html"

# ------------------------------ 3. DNS ---------------------------------------
cp -p "$ZONA" "$ZONA_BACKUP" || error "no se pudo hacer copia de la zona"
HECHO_DNS=1

# Serial con formato AAAAMMDDnn: si ya es de hoy se suma 1, si no, hoy + 01
SERIAL_ACTUAL=$(awk '/; *serial/ {print $1; exit}' "$ZONA")
HOY=$(date +%Y%m%d)
if [ "${SERIAL_ACTUAL:0:8}" = "$HOY" ]; then
    SERIAL_NUEVO=$((SERIAL_ACTUAL + 1))
else
    SERIAL_NUEVO="${HOY}01"
fi
sed -i -E "s/^([[:space:]]*)${SERIAL_ACTUAL}([[:space:]]*; *serial)/\1${SERIAL_NUEVO}\2/" "$ZONA"
printf '%-8s IN  CNAME   srv\n' "$NOMBRE" >> "$ZONA"

# Validar la zona ANTES de recargar; si no es válida se restaura la copia
if ! named-checkzone -q "$DOMINIO" "$ZONA"; then
    error "la zona DNS no es válida tras el cambio (se restaura la copia)"
fi
systemctl reload named || error "no se pudo recargar BIND"
info "DNS: ${NOMBRE}.${DOMINIO} -> srv (serial ${SERIAL_ACTUAL} -> ${SERIAL_NUEVO})"

# ------------------------------ 4. Apache ------------------------------------
cat > "${APACHE_SITES}/${NOMBRE}.${DOMINIO}.conf" <<EOF || error "no se pudo crear el sitio de Apache"
<VirtualHost *:80>
    ServerName ${NOMBRE}.${DOMINIO}
    DocumentRoot ${HOSTING_DIR}/${NOMBRE}/public_html

    <Directory ${HOSTING_DIR}/${NOMBRE}/public_html>
        # Sin listado de directorios
        Options -Indexes
        AllowOverride None
        Require all granted
    </Directory>

    # Registros separados por cliente
    ErrorLog \${APACHE_LOG_DIR}/${NOMBRE}_error.log
    CustomLog \${APACHE_LOG_DIR}/${NOMBRE}_access.log combined
</VirtualHost>
EOF
HECHO_APACHE=1
a2ensite -q "${NOMBRE}.${DOMINIO}.conf" >/dev/null || error "a2ensite falló"
apache2ctl configtest >/dev/null 2>&1 || error "la configuración de Apache no es válida"
systemctl reload apache2 || error "no se pudo recargar Apache"
info "Sitio de Apache activado: http://${NOMBRE}.${DOMINIO}"

# ------------------------------ Resumen --------------------------------------
cat <<EOF

=================================================================
  ALTA COMPLETADA: ${NOMBRE}
=================================================================
  Web:              http://${NOMBRE}.${DOMINIO}
  Servidor FTPS:    ftp.${DOMINIO}  (puerto 21, FTPS explícito)
  Modo pasivo:      puertos 30000-30100
  Usuario:          ${NOMBRE}
  Contraseña:       ${PASS_CLIENTE}
  Carpeta web:      /public_html
=================================================================
  Guarde la contraseña: no se vuelve a mostrar.
EOF
exit 0
