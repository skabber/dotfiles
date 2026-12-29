# InkReader web server: the jars the InkReader repo's CI attaches to its rolling `latest`
# release (InkReader/WEB-PLAN.md), wrapped with a JDK. The dotfiles pin only the hash: after a
# push to main, copy it from the `InkReader-server-latest.zip.sha256` asset beside the zip
# (https://nixos.tail69fe1.ts.net:3000/skabber/InkReader/releases) and rebuild.
{ lib, stdenvNoCC, fetchurl, unzip, jdk17, makeWrapper }:

stdenvNoCC.mkDerivation {
  pname = "inkread-server";
  version = "0-unstable";

  src = fetchurl {
    url = "https://nixos.tail69fe1.ts.net:3000/skabber/InkReader/releases/download/latest/InkReader-server-latest.zip";
    # CI has not published this artefact yet: the first push to main that carries server/ does.
    # Until then the hash is a placeholder, and `nixos-rebuild` fails fetching it by design.
    sha256 = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
  };

  nativeBuildInputs = [ unzip makeWrapper ];
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm644 *.jar -t $out/share/inkread-server
    makeWrapper ${jdk17}/bin/java $out/bin/inkread-server \
      --set-default JAVA_HOME ${jdk17} \
      --add-flags "-Xmx512m -cp $out/share/inkread-server/* com.inkreader.server.MainKt"
    runHook postInstall
  '';

  meta = with lib; {
    description = "The hosted web reader for InkReader: the shared sync rules on the JVM, a JSON API and the static site";
    license = licenses.unfree;
    mainProgram = "inkread-server";
    platforms = platforms.linux;
  };
}
