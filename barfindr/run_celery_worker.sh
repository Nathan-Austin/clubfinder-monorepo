#!/bin/bash
# Runs from the venv in barfindr/.venv (python3 -m venv, barfindr/requirements.txt)
export PYTHONPATH=/home/nathan/clubfinder/barfindr/src
cd /home/nathan/clubfinder/barfindr
exec .venv/bin/celery -A src.barfindr.celery:app worker --loglevel=info -Q celery,spotify,maintenance
