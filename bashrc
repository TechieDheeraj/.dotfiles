# ~/.bashrc: executed by bash(1) for non-login shells.
# see /usr/share/doc/bash/examples/startup-files (in the package bash-doc)
# for examples

# If not running interactively, don't do anything
export BASH_SILENCE_DEPRECATION_WARNING=1
case $- in
    *i*) ;;
      *) return;;
esac

# don't put duplicate lines or lines starting with space in the history.
# See bash(1) for more options
HISTCONTROL=ignoreboth

# append to the history file, don't overwrite it
shopt -s histappend

# for setting history length see HISTSIZE and HISTFILESIZE in bash(1)
HISTSIZE=1000
HISTFILESIZE=2000

# check the window size after each command and, if necessary,
# update the values of LINES and COLUMNS.
shopt -s checkwinsize

# If set, the pattern "**" used in a pathname expansion context will
# match all files and zero or more directories and subdirectories.
#shopt -s globstar

# make less more friendly for non-text input files, see lesspipe(1)
[ -x /usr/bin/lesspipe ] && eval "$(SHELL=/bin/sh lesspipe)"

# set variable identifying the chroot you work in (used in the prompt below)
if [ -z "${debian_chroot:-}" ] && [ -r /etc/debian_chroot ]; then
    debian_chroot=$(cat /etc/debian_chroot)
fi

# set a fancy prompt (non-color, unless we know we "want" color)
case "$TERM" in
    xterm-color|*-256color) color_prompt=yes;;
esac

# uncomment for a colored prompt, if the terminal has the capability; turned
# off by default to not distract the user: the focus in a terminal window
# should be on the output of commands, not on the prompt
#force_color_prompt=yes

if [ -n "$force_color_prompt" ]; then
    if [ -x /usr/bin/tput ] && tput setaf 1 >&/dev/null; then
	# We have color support; assume it's compliant with Ecma-48
	# (ISO/IEC-6429). (Lack of such support is extremely rare, and such
	# a case would tend to support setf rather than setaf.)
	color_prompt=yes
    else
	color_prompt=
    fi
fi

#if [ "$color_prompt" = yes ]; then
#    PS1='${debian_chroot:+($debian_chroot)}\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
#else
#    PS1='${debian_chroot:+($debian_chroot)}\u@\h:\w\$ '
#fi
#unset color_prompt force_color_prompt

# If this is an xterm set the title to user@host:dir
case "$TERM" in
xterm*|rxvt*)
    PS1="\[\e]0;${debian_chroot:+($debian_chroot)}\u@\h: \w\a\]$PS1"
    ;;
*)
    ;;
esac

# enable color support of ls and also add handy aliases
if [ -x /usr/bin/dircolors ]; then
    test -r ~/.dircolors && eval "$(dircolors -b ~/.dircolors)" || eval "$(dircolors -b)"
    alias ls='ls --color=auto'
    #alias dir='dir --color=auto'
    #alias vdir='vdir --color=auto'

    alias grep='grep --color=auto'
    alias fgrep='fgrep --color=auto'
    alias egrep='egrep --color=auto'
fi

# colored GCC warnings and errors
#export GCC_COLORS='error=01;31:warning=01;35:note=01;36:caret=01;32:locus=01:quote=01'

# some more ls aliases
#alias ll='ls -alF'
alias ls='ls -G'
alias la='ls -A'
alias l='ls -CF'

# Add an "alert" alias for long running commands.  Use like so:
#   sleep 10; alert
alias alert='notify-send --urgency=low -i "$([ $? = 0 ] && echo terminal || echo error)" "$(history|tail -n1|sed -e '\''s/^\s*[0-9]\+\s*//;s/[;&|]\s*alert$//'\'')"'

# Alias definitions.
# You may want to put all your additions into a separate file like
# ~/.bash_aliases, instead of adding them here directly.
# See /usr/share/doc/bash-doc/examples in the bash-doc package.

if [ -f ~/.bash_aliases ]; then
    . ~/.bash_aliases
fi

# enable programmable completion features (you don't need to enable
# this, if it's already enabled in /etc/bash.bashrc and /etc/profile
# sources /etc/bash.bashrc).
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi

# MY CHANGES

export GOROOT=/usr/local/go
export GOPATH=$HOME/go
export PATH=$GOPATH/bin:$GOROOT/bin:$PATH
export VIMPATH=$HOME/.vim/

export PS1='\[\033[01;32m\]welcome ${debian_chroot:+($debain_chroot)}\[\033[01;32m\]\u \nDIR: [ \[\033[33m\]\w \[\033[01;36m\]]\[\033[01;31m\]\n>>> \[\033[00m\]'

# Funtions
o () { xdg-open $1; }
psg () { ps -eaf | grep -i $1; }
extract() {
	if [ -f $1 ]; then 
		case $1 in 
			*.tgz)		tar -xvzf $1 ;;
			*.bz2)		bunzip2 $1 ;;
			*.gz)		gunzip $1 ;;
			*.zip)		unzip $1 ;;
			*.tar.bz2)	tar -xvjf $1 ;;
			*.tar.gz)	tar -xvzf $1 ;;
			*.tar)		tar -xvf $1 ;;
			*)			echo -e "\033[01;31mDon't Know How to Extract" ;;
		esac
	else
		echo -e "\033[01;31m$1 is not Valid File"
	fi
}

# git
alias gs="git status"
alias gr="git remote -v"
alias gps="git push origin"
alias gc="git commit -m"
alias ga="git add"
alias gl="git log"
alias gd="git diff"
alias gdab="git for-each-ref --format '%(refname:short)' refs/heads | xargs git branch -D"
alias gca="git commit --amend -m"
alias gch="git checkout"
alias gchn="git checkout -b"
alias gf="git fetch -p"
alias gpo="git pull origin"
alias gst="git stash"
alias gsp="git stash pop"
alias gsc="git stash clear"
alias gsl="git stash list"
alias grs="git reset --soft"
alias grh="git reset --hard"
alias gspp="gst;gpl;gsp"
function gg() {
	ga .
	gc "$1"
	gps
}

:<<comm
# web dev
# delete mongodb database
alias ddb="mongo --quiet --eval 'db.getMongo().getDBNames().forEach(function(i){db.getSiblingDB(i).dropDatabase()})'"
# load environment variables and start localhost
alias nodemon="source app-env;nodemon"
# share localhost for testing
alias host="ssh -R 80:localhost:1729 ssh.localhost.run"
comm

alias py="python2"
alias py3="python3"

alias r="tput reset"
alias eb="subl ~/.bashrc"
alias s="subl "

# Aliases
alias p='cat'
alias q='exit'
alias ..='cd ..'
alias ...='cd ../../'
alias ....='cd ../../../'
alias sls='screen -list'
alias docs='cd ~/Documents'
alias dloads='cd ~/Downloads'
alias dtop='cd ~/Desktop'
alias ls='ls --color'
alias rm='rm -i'
alias cp='cp -i'
alias mv='mv -i'
alias vi='vim'
alias ll='ls -la'
alias hiu='history -n'		# get latest history cmds from other terminals too
alias t='tmux'
alias tls='tmux list-session'
alias chkport='sudo netstat -nplt'
alias chkportu='sudo netstat -nplu'
alias g++='g++ --std=c++17 -I$VIMPATH/headers -include-pch $VIMPATH/headers/bits/stdc++.h.gch'
#g++(){ /usr/bin/g++ --std=c++17 -I$VIMPATH/headers -include-pch $VIMPATH/headers/bits/stdc++.h.gch -Wall -Wno-misleading-indentation -fsanitize=address -fsanitize=undefined $@ -o a.out && ./a.out;}
#g++(){ /usr/bin/g++ --std=c++17 -I$VIMPATH/headers -include-pch $VIMPATH/headers/bits/stdc++.h.gch -Wno-misleading-indentation -Wno-unknown-pragmas -fsanitize=undefined $@ -o a.out && ./a.out;}
fime() { grep -irn $1 ~/.bashrc; }
tat() { tmux att -t $1; }
export EDITOR=vim
export TERM='screen-256color'

# Herdr Bash history (managed loader)
if [ -n "${BASH_VERSION:-}" ]; then
  _herdr_history_config=${XDG_CONFIG_HOME:-$HOME/.config}
  case $_herdr_history_config in /*) ;; *) _herdr_history_config=$HOME/.config ;; esac
  if [ -r "$_herdr_history_config/herdr/bash-history.bash" ]; then
    . "$_herdr_history_config/herdr/bash-history.bash"
  fi
  unset _herdr_history_config
fi
