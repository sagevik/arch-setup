# Managed by arch-setup: user script/tool dirs first in PATH for every login
# shell (bash and zsh: /etc/zsh/zprofile sources /etc/profile). The Mango session
# inherits it, and mango-session passes PATH on to systemd/D-Bus services.
for _d in "$HOME/.local/bin" "$HOME/scripts/bin"; do
    case ":$PATH:" in
        *":$_d:"*) ;;
        *) PATH="$_d:$PATH" ;;
    esac
done
unset _d
export PATH
