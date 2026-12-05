# Alojamiento web para agenciaribelles.lan

Plataforma de alojamiento con DNS (BIND9), directorio (OpenLDAP), transferencia
segura (ProFTPD + mod_ldap + FTPS explícito) y webs (Apache), con alta de
clientes automatizada.

- Servidor: `srv` / `ns1` → 192.168.50.10 (WSL2, Ubuntu 26.04 LTS)
- Dominio: `agenciaribelles.lan` · Base LDAP: `dc=agenciaribelles,dc=lan`

## Contenido

| Carpeta | Contenido |
|---|---|
| `sistema/` | `red-agencia.service` (interfaz `agencia` con 192.168.50.10), `wsl.conf` y `resolv.conf` (el cliente usa srv como DNS), `default-slapd` (LDAP solo en 127.0.0.1) |
| `dns/` | `named.conf.options` (ACL, recursión solo red interna, sin transferencias), `named.conf.local`, zona directa e inversa |
| `ldap/` | `base.ldif` (OUs, grupo clientes GID 5000, cuenta cn=proftpd), `acl.ldif`, `cliente-prueba.ldif` (ejemplo de cliente) |
| `ftp/` | `agencia.conf` (mod_ldap, jaula, puertos pasivos), `tls.conf` (FTPS obligatorio), `proftpd.crt`, `modules.conf` |
| `apache/` | `plantilla-vhost.conf` (sitio por cliente, sin listado, logs separados) |
| `scripts/` | `alta-cliente.sh` (alta automática de clientes) |

## Uso

    sudo install -m 750 scripts/alta-cliente.sh /usr/local/sbin/
    sudo alta-cliente.sh <nombre>

El script pide la contraseña del administrador LDAP por teclado.

## Secretos

No hay contraseñas ni claves privadas en el repositorio:
- En `ftp/agencia.conf` la contraseña de `cn=proftpd` aparece como `CAMBIAR`.
- En los LDIF, `userPassword: {CRYPT}x` es un valor inválido; la contraseña real se asigna con `ldappasswd`.
- `.gitignore` excluye `*.key`, `*.pem` y ficheros de contraseñas.
