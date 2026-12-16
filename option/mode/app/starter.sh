#!/usr/bin/env bash
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd -P )
cd -- "$SCRIPT_DIR" || exit 1

STARTER_DIR=".starter"
export OCI_STARTER_APP_DIR="$SCRIPT_DIR"
if [[ "$1" == cleanup ]]; then
  if [[ -L "$STARTER_DIR" || ! -f "$STARTER_DIR/starter.sh" ]]; then
    echo "ERROR: $STARTER_DIR must be a local Starter directory." >&2
    exit 1
  fi
  exec "$STARTER_DIR/starter.sh" "$@"
fi

if [ -f $STARTER_DIR/starter.sh ]; then
  echo "-- Synchronizing the source files with directory $STARTER_DIR --"
  if [ -d app ]; then
    rsync -avh app/ $STARTER_DIR/src/app
  fi
  if [ -d src ]; then
    rsync -avh src/ $STARTER_DIR/src/app/src
    if [ -f build_app.sh ]; then
      cp build_app.sh $STARTER_DIR/src/app/.
    fi
  fi
  if [ -d db ]; then
    rsync -avh db/ $STARTER_DIR/src/db
  fi
  if [ -d ui ]; then
    rsync -avh ui/ $STARTER_DIR/src/ui
  fi
  if [ -d terraform ]; then
    rsync -avh terraform/ $STARTER_DIR/target/app_terraform
    cp -R $STARTER_DIR/target/app_terraform/* $STARTER_DIR/src/terraform
  fi
  if [ -f terraform.tfvars ]; then
    rm $STARTER_DIR/terraform.tfvars
    ln -s ../terraform.tfvars $STARTER_DIR/terraform.tfvars
  fi
  if [ -f done.sh ]; then
    rm $STARTER_DIR/src/done.sh
    ln -s ../../done.sh $STARTER_DIR/src/done.sh
  fi
  # cp done.txt starter/.
  $STARTER_DIR/starter.sh $@
else
  echo "Error: $STARTER_DIR directory is missing"
fi  
exit ${PIPESTATUS[0]}

