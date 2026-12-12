# Tributiza Installer

Instalador oficial de despliegue para **Tributiza** (sin clonar código fuente) en servidores VPS o máquinas virtuales Linux.

## Requisitos

- Servidor Linux (Ubuntu/Debian recomendado para instalación automática de Docker Engine).
- Token de acceso de GitHub (PAT Classic de solo lectura) emitido con tu licencia.

## Instalación rápida (modo interactivo)

```bash
curl -fsSL https://raw.githubusercontent.com/JDPA-Software-Solutions/tributiza-installer/main/install.sh -o install.sh && bash install.sh
```

El instalador solicitará de forma interactiva:
1. **Token de acceso** (entrada oculta).
2. **Dominio de la API** (por ejemplo `api.tudominio.com`, o `Enter` para usar `localhost` en pruebas locales).
3. **Instalación de Docker Engine** (si aún no está instalado en Ubuntu/Debian).

Al finalizar, el sistema queda instalado en `/opt/tributiza` con el comando global `tributiza`:

```bash
tributiza --version
tributiza estado
tributiza ejecutar
tributiza respaldo
tributiza actualizar --comprobar
```

## Instalación automatizada (sin prompts)

```bash
curl -fsSL https://raw.githubusercontent.com/JDPA-Software-Solutions/tributiza-installer/main/install.sh -o install.sh
export GH_TOKEN="<tu-token-de-acceso>"
bash install.sh --domain api.tudominio.com --install-docker --non-interactive
```

## Actualización desde una versión previa

Si el servidor ya tiene `tributiza` instalado (a partir de `v0.1.0-rc.4`):

```bash
tributiza actualizar
```

Si el servidor tiene una versión anterior (con `tributiza-ops`), ejecuta nuevamente el instalador sobre `/opt/tributiza` para migrar al comando global `tributiza`:

```bash
curl -fsSL https://raw.githubusercontent.com/JDPA-Software-Solutions/tributiza-installer/main/install.sh -o install.sh && bash install.sh
```
