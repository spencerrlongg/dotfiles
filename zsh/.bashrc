. "$HOME/.atuin/bin/env"

[[ -f ~/.bash-preexec.sh ]] && source ~/.bash-preexec.sh
eval "$(atuin init bash)"

# Added by LM Studio CLI (lms)
export PATH="$PATH:/Users/spencer/.lmstudio/bin"
# End of LM Studio CLI section

. "$HOME/.cargo/env"

. "$HOME/.config/laravel-cli/env.sh"
