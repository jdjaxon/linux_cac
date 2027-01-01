#!/usr/bin/env bash

# cac_setup.sh
# Description: Setup a Linux environment for Common Access Card use.

set -euo pipefail

main ()
{
    EXIT_SUCCESS=0                      # Success exit code
    E_NOTROOT=86                        # Non-root exit error
    E_BROWSER=87                        # Browser-related error (e.g. no browser installed)
    E_DATABASE=88                       # No database located
    E_NOPKCS11=89                       # opensc not found or not registered
    DWNLD_DIR="/tmp"                    # Location to place artifacts

    chrome_exists=false                 # Google Chrome, Chromium, or Brave is installed
    ff_exists=false                     # Firefox is installed
    snap_ff=false                       # Snapped Firefox
    ff_profile_dir=""                   # Firefox profile directory

    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=a

    CERT_EXTENSION="cer"
    DB_FILENAME="cert9.db"
    CERT_FILENAME="AllCerts"
    BUNDLE_FILENAME="AllCerts.zip"
    CERT_URL="https://militarycac.com/maccerts/$BUNDLE_FILENAME"

    root_check
    user_check
    browser_check
    mapfile -t databases < <(find "$ORIG_HOME" -name "$DB_FILENAME" 2>/dev/null | grep "firefox\|pki" | grep -v "Trash\|/snap/.*pki/nssdb")
    # Check if databases were found properly
    if [ "${#databases[@]}" -eq 0 ]
    then
        print_err "No valid databases located. Try running, then closing Firefox, then start this script again."
        echo -e "\tExiting..."

        exit "$E_DATABASE"
    fi

    # Install middleware and necessary utilities
    print_info "Installing middleware and essential utilities..."
    apt update
    apt install -y libpcsclite1 pcscd libccid libpcsc-perl pcsc-tools libnss3-tools unzip wget opensc
    print_info "Done"

    # A previous run may have aborted before reaching its cleanup. Start from a
    # clean slate so this run cannot trip over what that one left behind.
    rm -rf "${DWNLD_DIR:?}"/{"$BUNDLE_FILENAME","$CERT_FILENAME"}

    # Pull all necessary files
    print_info "Downloading DoD certificates..."
    wget -nv -O "$DWNLD_DIR/$BUNDLE_FILENAME" "$CERT_URL"
    print_info "Done."

    # Unzip cert bundle
    if [ -e "$DWNLD_DIR/$BUNDLE_FILENAME" ]
    then
        mkdir -p "$DWNLD_DIR/$CERT_FILENAME"
        unzip -o "$DWNLD_DIR/$BUNDLE_FILENAME" -d "$DWNLD_DIR/$CERT_FILENAME"
    fi

    # Import certificates into cert9.db databases for browsers
    for db in "${databases[@]}"
    do
        if [ -n "$db" ]
        then
            import_certs "$db"
        fi
    done

    print_info "Enabling pcscd service to start on boot..."
    systemctl enable pcscd.socket
    print_info "Done"

    # Connect snapped Firefox to the pcscd socket
    if [ "$snap_ff" == true ]
    then
        print_info "Connecting snapped Firefox to the pcscd socket..."
        if ! snap connect firefox:pcscd
        then
            print_err "Failed to connect. Try upgrading with 'apt upgrade' and 'snap refresh' first."
            exit "$E_BROWSER"
        fi
    fi

    # Register the PKCS11 module in every detected NSS database (Firefox + Chrome)
    opensc_lib=$(find_opensc_pkcs11)
    if [ -z "$opensc_lib" ]
    then
        print_err "Could not locate opensc-pkcs11.so to register the PKCS11 module."
        exit "$E_NOPKCS11"
    else
        for db in "${databases[@]}"
        do
            if [ -n "$db" ]
            then
                register_pkcs11_module "$(dirname "$db")" "$opensc_lib"
            fi
        done
    fi


    # Remove artifacts
    print_info "Removing artifacts..."
    if rm -rf "${DWNLD_DIR:?}"/{"$BUNDLE_FILENAME","$CERT_FILENAME"} 2>/dev/null
    then
        print_info "Done. A reboot may be required."
    else
        print_err "Failed to remove artifacts. Artifacts were stored in ${DWNLD_DIR}."
    fi

    exit "$EXIT_SUCCESS"
} # main


# Prints message with red [ERROR] tag before the message
print_err ()
{
    ERR_COLOR='\033[0;31m'  # Red for error messages
    NO_COLOR='\033[0m'      # Revert terminal back to no color
    echo -e "${ERR_COLOR}[ERROR]${NO_COLOR} $1"
} # print_err


# Prints message with yellow [INFO] tag before the message
print_info ()
{
    INFO_COLOR='\033[0;33m' # Yellow for notes
    NO_COLOR='\033[0m'      # Revert terminal back to no color
    echo -e "${INFO_COLOR}[INFO]${NO_COLOR} $1"
} # print_info


# Check to ensure the script is executed as root
root_check ()
{
    # Only users with $UID 0 have root privileges
    local ROOT_UID=0

    # Ensure the script is ran as root
    if [ "${EUID:-$(id -u)}" -ne "$ROOT_UID" ]
    then
        print_err "Please run this script as root."
        exit "$E_NOTROOT"
    fi
} # root_check


# Find the user to set up
user_check ()
{
    SUDO_USER="${SUDO_USER:-$(logname 2>/dev/null || id -un)}"
    ORIG_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    print_info "Configuring CAC support for ${SUDO_USER} (${ORIG_HOME})..."
} # user_check


# Run Firefox to ensure the profile directory has been created
run_firefox ()
{
    print_info "Starting Firefox silently to complete post-install actions..."
    sudo -H -u "$SUDO_USER" firefox --headless --first-startup --screenshot /dev/null about:blank &>/dev/null || true
    print_info "Done running Firefox."
} # run_firefox


# Run Chrome, Chromium, or Brave to ensure .pki directory has been created
run_chrome ()
{
    local chrome_cmd="$1"

    print_info "Running ${chrome_cmd} to ensure it has completed post-install actions..."
    sudo -H -u "$SUDO_USER" "$chrome_cmd" --headless --disable-gpu --screenshot=/dev/null about:blank &>/dev/null || true
    print_info "Done running ${chrome_cmd}."
} # run_chrome


# Discovery of browsers installed on the user's system
# Sets appropriate flags to control the flow of the installation, depending on
# what is needed for the individual user
browser_check ()
{
    print_info "Checking for Firefox, Chrome, Chromium, and Brave..."
    check_for_firefox
    check_for_chrome

    # Browser check results
    if [ "$ff_exists" == false ] && [ "$chrome_exists" == false ]
    then
        print_err "No supported version of Mozilla Firefox, Google Chrome, Chromium, OR Brave has been detected."
        print_info "Please install at least one to proceed."
        exit "$E_BROWSER"
    fi
} # browser_check


# Attempt to find an installed version of Firefox on the user's system
# Determines whether the version is installed via snap or apt
check_for_firefox ()
{
    if command -v firefox >/dev/null
        then
            # Run Firefox to ensure .mozilla directory has been created
            print_info "Running Firefox to generate profile directory..."
            run_firefox
            print_info "Done."

            ff_exists=true
            db_location="$(find "$ORIG_HOME" -name "$DB_FILENAME" 2>/dev/null | grep "firefox" | grep -v "Trash")" || true
            if [ -n "$db_location" ]
            then
                ff_profile_dir="$(dirname "$db_location")"
                print_info "Found Firefox with profile in ${ff_profile_dir}"
            else
                print_info "Found Firefox, but it has no certificate database yet."
            fi

            if command -v firefox | grep snap >/dev/null
            then
                snap_ff=true
                print_info "This version of Firefox was installed as a snap package"
            elif command -v firefox | xargs grep -Fq "exec /snap/bin/firefox"
            then
                snap_ff=true
                print_info "This version of Firefox was installed as a snap package with a launch script"
            else
                print_info "This is not a snap-installed version of Firefox."
            fi
        else
            print_info "Firefox not found."
        fi
} # check_for_firefox


# Attempt to find Google Chrome, Chromium, or Brave on the user's system
check_for_chrome ()
{
    local chrome_cmd chrome_path

    # Brave's packages install "brave-browser", its snap installs "brave"
    for chrome_cmd in google-chrome chromium brave-browser brave
    do
        chrome_path="$(command -v "$chrome_cmd")" || continue

        if [[ "$chrome_path" == *snap* ]]
        then
            print_info "Skipping ${chrome_cmd}, snap packages are not supported."
            continue
        fi

        chrome_exists=true
        print_info "Found ${chrome_cmd}."
        # Run Chrome to ensure .pki directory has been created
        run_chrome "$chrome_cmd"
    done

    if [ "$chrome_exists" == false ]
    then
        print_info "Chrome, Chromium, and Brave not found."
    fi
} # check_for_chrome


# Integrate all certificates into the databases for existing browsers
import_certs ()
{
    db=$1
    db_root="$(dirname "$db")"
    if [ -n "$db_root" ]
    then
        case "$db_root" in
            *"pki"*)
                print_info "Importing certificates for Chrome..."
                echo
                ;;
            *"firefox"*)
                print_info "Importing certificates for Firefox..."
                echo
                ;;
        esac

        print_info "Loading certificates into $db_root "
        echo

        for cert in "$DWNLD_DIR/$CERT_FILENAME/"*."$CERT_EXTENSION"
        do
            echo "Importing $cert"
            certutil -d sql:"$db_root" -A -t TC -n "$cert" -i "$cert"
        done
    fi

    print_info "Done."
    echo
} # import_certs


# Locate opensc-pkcs11.so on the system
find_opensc_pkcs11 ()
{
    local lib_path

    lib_path=$(dpkg -L opensc 2>/dev/null | grep 'opensc-pkcs11\.so$' | head -1) || true
    if [ -z "$lib_path" ]
    then
        # potential for non-debian-based systems
        lib_path=$(find /usr/lib /usr/local/lib -name 'opensc-pkcs11.so' 2>/dev/null | head -1) || true
    fi
    echo "$lib_path"
} # find_opensc_pkcs11


# Register opensc-pkcs11.so as a PKCS11 module in a single NSS database dir.
register_pkcs11_module ()
{
    local db_dir="$1"
    local lib_path="$2"
    local line module="" modules

    # modutil refuses to add a module that is already registered, so drop any
    # previous registration first. This also refreshes a stale library path.
    modules="$(sudo -H -u "$SUDO_USER" modutil -dbdir "sql:${db_dir}" -list 2>/dev/null)" || true
    if [[ "$modules" == *"CAC Module"* ]]
    then
        print_info "Removing previous PKCS11 module registration in ${db_dir}..."
        sudo -H -u "$SUDO_USER" modutil -dbdir "sql:${db_dir}" \
            -delete "CAC Module" -force
    fi

    while read -r line
    do
        case "$line" in
            [0-9]*". "*)
                module="${line#*. }"
                ;;
            "library name: "*)
                if [ "$module" != "CAC Module" ] \
                    && [ "$(readlink -f "${line#library name: }")" == "$(readlink -f "$lib_path")" ]
                then
                    print_info "Already registered as \"${module}\" in ${db_dir}."
                    return
                fi
                ;;
        esac
    done <<< "$modules"

    print_info "Registering PKCS11 module in ${db_dir}..."
    if ! sudo -H -u "$SUDO_USER" modutil -dbdir "sql:${db_dir}" \
        -add "CAC Module" -libfile "$lib_path" -force
    then
        print_err "Could not register the PKCS11 module in ${db_dir}."
        exit "$E_NOPKCS11"
    fi
} # register_pkcs11_module


main
