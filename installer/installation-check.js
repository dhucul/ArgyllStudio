// Requirements are embedded by prepare-installer.py; no shell or Homebrew is run here.
function findArgyllDirectory() {
    for (var i = 0; i < argyllRequirements.directories.length; i++) {
        var directory = argyllRequirements.directories[i];
        var complete = true;
        for (var j = 0; j < argyllRequirements.tools.length; j++) {
            if (!system.files.fileExistsAtPath(directory + '/' + argyllRequirements.tools[j])) {
                complete = false;
                break;
            }
        }
        if (complete) { return directory; }
    }
    return null;
}

function installationCheck() {
    if (system.compareVersions(system.version.ProductVersion, argyllRequirements.minimum_macos) < 0) {
        my.result.type = 'Fatal';
        my.result.title = 'A newer macOS version is required';
        my.result.message = 'Argyll Studio requires macOS ' + argyllRequirements.minimum_macos + ' or later.';
        return false;
    }
    return true;
}
