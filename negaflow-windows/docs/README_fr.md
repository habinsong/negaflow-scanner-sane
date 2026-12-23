<h1 align="center">negaflow-scanner-sane for Windows</h1>

<p align="center">Le module qui relie les scanners de film SANE à negaflow sous Windows</p>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/version-1.1.3-EF8B26" alt="1.1.3"></a>
  <a href="#"><img src="https://img.shields.io/badge/Windows-11-0078D4?logo=windows&logoColor=white" alt="Windows 11"></a>
  <a href="../../LICENSE"><img src="https://img.shields.io/badge/license-GPL--2.0--or--later-6E7781" alt="GPL 2.0+"></a>
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="README_ko.md">한국어</a> ·
  <a href="README_ja.md">日本語</a> ·
  <a href="README_zh-Hans.md">简体中文</a> ·
  <strong>Français</strong> ·
  <a href="README_de.md">Deutsch</a>
</p>

<p align="center">
  <a href="../../README_fr.md">Documentation commune</a> ·
  <a href="../../negaflow-mac/docs/README_fr.md">macOS</a>
</p>

---

## Ce qu'il faut

- Windows 11, 64 bits
- negaflow 1.1.1 ou plus récent, installé au préalable
- Un scanner de film pris en charge par SANE

Les binaires SANE sont dans l'installateur. Il n'y a rien d'autre à télécharger.

## Installation

Téléchargez `negaflow-sane-1.1.3-win-x64.exe` depuis
[Releases](https://github.com/habinsong/negaflow-scanner-sane/releases) et lancez-le.

1. Choisissez une langue et suivez les indications.
2. Vers la fin, il demande s'il faut ouvrir le chemin scanner. C'est la seule étape qui
   demande une confirmation administrateur.
3. Redémarrez negaflow et les contrôles scanner apparaissent.

## Utiliser VueScan ou SilverFast en même temps

C'est possible.

Ce module parle à l'appareil par le chemin de pilote scanner que Windows fournit déjà
(`usbscan.sys`). Il ne remplace pas le pilote et ne l'écrase pas, donc ce qu'utilisaient vos
autres logiciels de numérisation reste en place.

La seule règle : un seul programme peut tenir le scanner à la fois. Fermez VueScan pendant
que vous numérisez dans negaflow, et inversement.

## Désinstallation

Prenez `Désinstaller le module scanner negaflow` dans le menu Démarrer, ou la liste des
applications dans les Paramètres.

Le désinstallateur demande une fois s'il faut annuler le chemin scanner ouvert à
l'installation. Si vous acceptez, Windows revient au pilote précédent. Si vous refusez, le
chemin reste. Dans les deux cas negaflow et vos photos ne sont pas touchés.

Seuls les fichiers installés sont supprimés. Ce que vous avez ajouté dans le dossier du module reste.

## Quand aucun scanner n'apparaît

Dans l'ordre.

1. **Avez-vous redémarré negaflow ?** L'application lit les modules au démarrage.
2. **Alimentation et USB.** Vérifiez que le scanner apparaît dans le Gestionnaire de
   périphériques comme périphérique d'imagerie.
3. **Un autre programme le tient-il ?** Fermez VueScan, SilverFast ou l'utilitaire du
   fabricant.
4. **Avez-vous refusé l'ouverture du chemin scanner à l'installation ?** Dans ce cas,
   relancez l'installateur et répondez oui cette fois.

Si rien n'y fait, vous pouvez regarder le module chercher lui-même.

```powershell
& "$env:LOCALAPPDATA\Negaflow\Plugins\sane\negaflow-scanner-sane.exe" detect
```

Un appareil trouvé revient en JSON. Une liste vide veut dire que SANE ne l'a pas vu. Un
message d'erreur vous dit ce qui a échoué.

`diagnose` à la place de `detect` affiche la version du module et le `scanimage.exe` utilisé. Joignez cette sortie quand vous signalez un problème.

## Quand une numérisation s'arrête en route

- Si le scanner est sur un concentrateur USB, branchez-le directement sur l'ordinateur.
  Les numérisations de film déplacent beaucoup de données et les concentrateurs en perdent
  parfois.
- Vérifiez que l'économie d'énergie ne coupe pas le port USB.
- Descendez d'un cran en résolution. Si ça passe, c'est la vitesse de transfert.

## Appareils vérifiés

| Scanner | Ce qui a été vérifié |
|---|---|
| Plustek OpticFilm 8100 | Aperçu et numérisation, plusieurs résolutions, couleur et gris, 8 et 16 bits |
| Epson Perfection V700 | Aperçu et numérisation, plusieurs résolutions, canal infrarouge, couleur et gris |

Ce sont les combinaisons réellement essayées. Un scanner absent de la liste peut très bien
fonctionner, il n'a simplement pas été vérifié.

## Compilation

```powershell
git clone https://github.com/habinsong/negaflow-scanner-sane.git
cd negaflow-scanner-sane

cmake -S negaflow-windows -B build -A x64 `
  "-DCMAKE_TOOLCHAIN_FILE=$env:VCPKG_ROOT\scripts\buildsystems\vcpkg.cmake" `
  -DVCPKG_TARGET_TRIPLET=x64-windows-static
cmake --build build --config Release
ctest --test-dir build -C Release --output-on-failure
```

Il faut Visual Studio 2022 ou plus récent, CMake 3.25 ou plus récent, et vcpkg (définissez `VCPKG_ROOT`).

Pour construire l'installateur :

La création du paquet demande un dossier contenant les sources de TIFF, zlib et RapidJSON liés statiquement. Téléchargez l'archive des sources correspondantes Windows de [v1.1.3](https://github.com/habinsong/negaflow-scanner-sane/releases/tag/v1.1.3) et indiquez son dossier extrait `source/plugin-dependencies` ; `C:\source\plugin-dependencies` ci-dessous est un exemple. Le script compare ces sources aux versions vcpkg installées. Il collecte aussi l'archive SANE d'origine, les paquets sources et les licences complètes de chaque DLL distribuée. Une source absente ou une version différente arrête la création du paquet. `zstd` doit être disponible dans MSYS2.

```powershell
.\negaflow-windows\scripts\build-installer.ps1 -PluginDependencySources C:\source\plugin-dependencies -Overwrite
```

Si les versions installées diffèrent de celles de ce dossier, assemblez d'abord un nouveau dossier. Le script reprend les archives et recettes que vcpkg a récupérées pour votre compilation, et la source NSIS du dossier précédent ; il ne télécharge rien.

```powershell
py -3 .\negaflow-windows\scripts\collect-plugin-sources.py --installed .\build\vcpkg_installed `
  --previous C:\source\plugin-dependencies --output C:\source\plugin-dependencies-new
```

## Documents liés

- [Documentation commune](../../README_fr.md)
- [Documentation macOS](../../negaflow-mac/docs/README_fr.md)
- [Provenance](../../PROVENANCE.md)
- [Mentions tierces](../../THIRD_PARTY_NOTICES.md)
