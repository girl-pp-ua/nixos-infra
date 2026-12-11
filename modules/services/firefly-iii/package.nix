{
  pkgs,
  lib,
  sidebarLinks ? [ ],
}:
# sidebarLinks: [ { icon = "bi-download"; text = "Import data"; url = "..."; } ] etc.
# also patches the remote user guard and /flush
lib.makeOverridable (
  args:
  let
    base = pkgs.firefly-iii.override args;
    sidebar = "resources/views/components/layout/sidebar.blade.php";
    exportItem = "<p>{{ __('firefly.export_data_menu') }}</p>";

    # closes the export <a>/<li>, the original closing tags then close the last link
    linkItems =
      "</a></li><li class=\"nav-item\"><hr class=\"mx-3 my-2\"></li><li class=\"nav-item\">"
      + lib.concatMapStringsSep "</a></li><li class=\"nav-item\">" (
        l:
        "<a href=\"${l.url}\" class=\"nav-link\"><em class=\"nav-icon bi ${l.icon}\"></em><p>${l.text}</p>"
      ) sidebarLinks;

    # passport's /oauth/authorize wants a StatefulGuard, so firefly-sync2's oauth connect 500s.
    # https://github.com/firefly-iii/firefly-iii/issues/6619
    guard = "app/Support/Authentication/RemoteUserGuard.php";
    guardClass = "class RemoteUserGuard implements Guard\n{";
    guardPatched = ''
      class RemoteUserGuard implements \Illuminate\Contracts\Auth\StatefulGuard
      {
          public function attempt(array $credentials = [], $remember = false): bool { return false; }
          public function once(array $credentials = []): bool { return false; }
          public function login(Authenticatable $user, $remember = false): void { $this->setUser($user); }
          public function loginUsingId($id, $remember = false): bool { return false; }
          public function onceUsingId($id): bool { return false; }
          public function logout(): void { $this->user = null; }
    '';
    debugController = "app/Http/Controllers/DebugController.php";
  in
  pkgs.runCommand "firefly-iii-${base.version}"
    {
      passthru = { inherit (base) phpPackage version; };
    }
    ''
      # laravel realpath()s app/ for command and listener discovery, so only vendor/ can be symlinks
      mkdir $out
      pushd ${base}
      shopt -s dotglob
      for e in *; do
        [ "$e" = vendor ] || cp -rP "$e" $out/
      done
      # composer's autoloader maps classes from its own __DIR__
      cp -rs ${base}/vendor $out/vendor
      chmod -R u+w $out
      for f in vendor/autoload.php vendor/composer/*.php; do
        rm $out/$f
        cp $f $out/$f
      done
      popd
      ${lib.optionalString (sidebarLinks != [ ]) ''
        rm $out/${sidebar}
        substitute ${base}/${sidebar} $out/${sidebar} \
          --replace-fail ${lib.escapeShellArg exportItem} ${lib.escapeShellArg (exportItem + linkItems)}
      ''}
      rm $out/${guard}
      substitute ${base}/${guard} $out/${guard} \
        --replace-fail "$(printf ${lib.escapeShellArg guardClass})" ${lib.escapeShellArg guardPatched}
      # /flush runs config:clear, and the cache from firefly-iii-setup is the only place the app key is
      rm $out/${debugController}
      substitute ${base}/${debugController} $out/${debugController} \
        --replace-fail "Artisan::call('config:clear');" ""
    ''
) { }
