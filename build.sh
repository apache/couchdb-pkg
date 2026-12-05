#!/usr/bin/env bash

# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements.  See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership.  The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
#   Unless required by applicable law or agreed to in writing,
#   software distributed under the License is distributed on an
#   "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
#   KIND, either express or implied.  See the License for the
#   specific language governing permissions and limitations
#   under the License.

# This is the main shell script to build CouchDB packages inside the
# couchdb-ci Docker images.

# stop on error
set -e

# Full build log. Can set BUILDKIT_PROGRESS=auto for a less noisy log.
export BUILDKIT_PROGRESS=${BUILDKIT_PROGRESS:-plain}

# This works if we're not called through a symlink
# otherwise, see https://stackoverflow.com/questions/59895/
SCRIPTPATH="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

# TODO derive these by interrogating the couchdb-ci repo rather than hard coding the list
DEBIANS="debian-bookworm debian-trixie"
UBUNTUS="ubuntu-jammy ubuntu-noble ubuntu-resolute"
CENTOSES="centos-8 centos-9 centos-10"
XPLAT_BASES="debian-bookworm debian-trixie ubuntu-jammy ubuntu-noble ubuntu-resolute centos-8 centos-9 centos-10"
XPLAT_ARCHES="arm64"
BINARY_API="https://apache.jfrog.io/artifactory"
ERLANGVERSION=${ERLANGVERSION:-27.3.4.18}
REPO_NAME="couch-dev"
UPLOAD_JOBS=${UPLOAD_JOBS:-4}

split-os-ver() {
  OLDIFS=$IFS
  IFS='-' tokens=( $1 )
  IFS=$OLDIFS
  os=${tokens[0]}
  version=${tokens[1]}
}

cannot-find-tarball() {
    echo Must supply path to tarball, either:
    echo '  - path/to/couchdb-VERSION.tar.gz or'
    echo '  - http(s)://url/to/couchdb-VERSION.tar.gz'
    echo
    exit 1
}

get-couch-tarball() {
  if [ $# -ne "1" ]
  then
    cannot-find-tarball
  fi
  ARG=$1
  if [ -f $ARG ]
  then
    # file
    cp $ARG . 2>/dev/null || true
    COUCHTARBALL=$(basename ${ARG})
  else
    if [[ $ARG =~ ^http.*$ ]]
    then
      #url
      # thank you, advanced bash scripting guide
      curl -O $ARG
      COUCHTARBALL=${ARG##*/}
    else
      usage
      exit 1
    fi
  fi
  echo Using ${COUCHTARBALL} to build packages...
  chmod 777 ${COUCHTARBALL}
}

bootstrap-builder() {
  # Setup buildkit (buildx) stuff
  echo " **** bootstrapping docker buildx builder **** "
  docker buildx inspect --bootstrap
}

build-couch() {
  # $1 - platform, for example: ubuntu-noble
  # CONTAINERARCH - arch, for example (amd64)
  split-os-ver $1
  local arch=${CONTAINERARCH:-amd64}
  echo " **** building $1 for ${arch} **** "
  docker buildx build \
      --platform linux/${arch} \
      --pull \
      --build-arg IMAGE=apache/couchdbci-${os}:${version}-erlang-${ERLANGVERSION} \
      --build-arg TARGET=$1 \
      --build-arg COUCHTARBALL=${COUCHTARBALL} \
      --output type=local,dest=${SCRIPTPATH}/pkgs/couch \
      ${SCRIPTPATH}
}

build-all-couch() {
  rm -rf ${SCRIPTPATH}/pkgs/couch/*
  for plat in $DEBIANS $UBUNTUS $CENTOSES; do
    build-couch $plat $*
  done
  for base in $XPLAT_BASES; do
    for arch in $XPLAT_ARCHES; do
      # nouveau packaging fails on ppc64le OSes see
      # https://github.com/apache/couchdb-pkg/issues/140 and Debian
      # changed their policy to not support s390x and ppc64le for LTSs
      echo " **** base:${base}  arch:${arch} ****"
      if ! [[
              ( ${base} == "centos-8" && ${arch} == "arm64" ) ||
              ( ${base} == "centos-8" && ${arch} == "ppc64le" ) ||
              ( ${base} == "centos-9" && ${arch} == "ppc64le" ) ||
              ( ${base} == "centos-10" && ${arch} == "ppc64le") ||
              ( ${base} == "debian-bookworm" && ${arch} == "ppc64le" ) ||
              ( ${base} == "debian-trixie" && ${arch} == "ppc64le" ) ||
              ( ${base} == "ubuntu-jammy" && ${arch} == "ppc64le" ) ||
              ( ${base} == "ubuntu-noble" && ${arch} == "ppc64le" ) ||
              ( ${base} == "ubuntu-resolute" && ${arch} == "ppc64le" )
      ]]; then
        CONTAINERARCH="${arch}" build-couch ${base}
      fi
    done
  done
}

# checksum for jfrog upload thinger. my uploads are slow so we use a
# local checksum and don't send the package if it didn't change
file-sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

binary-upload() {
  # $1 - package file, $2 - dest url
  #
  # First we try a checksum check then do a real upload
  local pkg=$1
  shift
  local sha256 url code ret body stats
  sha256=$(file-sha256 "${pkg}")
  for url in "$@"; do
    code=$(curl --silent --output /dev/null --write-out '%{http_code}' \
      --request PUT --user "${BINARY_CREDS}" \
      --header "X-Checksum-Deploy: true" \
      --header "X-Checksum-Sha256: ${sha256}" \
      "${url}") || true
    if [[ ${code} == 201 ]]; then
      echo "Checked by checksum. Already there, so all good: ${url}"
      continue
    fi
    ret=$(curl --silent --show-error \
      --write-out '\n%{http_code} %{size_upload} %{time_total}' \
      --request PUT --upload-file "${pkg}" --user "${BINARY_CREDS}" \
      "${url}" 2>&1) || true
    stats=${ret##*$'\n'}
    body=${ret%$'\n'*}
    if [[ ${stats%% *} == 201 ]]; then
      echo "Uploaded ${url} $(echo "${stats}" | awk \
        '{printf "(%.1f MB in %ds, %.2f MB/s)", $2/1048576, $3, $2/1048576/$3}')"
    else
      echo "Failed upload ${pkg} to ${url}, body:${body} stats:${stats}"
      return 1
    fi
  done
}

upload-job() {
  # Run a poor man's parallel uploaded (UPLOAD_JOBS at a time)
  while [ "$(jobs -rp | wc -l)" -ge "${UPLOAD_JOBS}" ]; do
    sleep 0.2
  done
  ( binary-upload "$@" || touch "${UPLOAD_FAILED}" ) &
}

upload-couch() {
  # invoke with one or more  plats as args, binaries should be in pkgs/couch/$plat/*
  if [ -z ${BINARY_CREDS+x} ]; then
    echo "Please set your upload credentials before using this command:"
    echo "  export BINARY_CREDS=<user@domain:KEYGOESHERE>"
    exit 1
  fi
  if [ -z ${REPO_NAME+x} ]; then
    echo "REPO_NAME variable must be set. Use couchdb or couchdb-dev."
    exit 1
  fi
  local tmpdir=$(mktemp -d)
  UPLOAD_FAILED="${tmpdir}/failed"
  local plat
  for plat in "$@"; do
    echo " **** uploading ${plat} to ${REPO_NAME} **** "
    for PKG in $(ls pkgs/couch/${plat}/*.deb 2>/dev/null); do
      # Example filename: couchdb_2.3.0~jessie_amd64.deb
      fname=${PKG##*/}
      REPO="${REPO_NAME}-deb"
      RELPATH="pool/C/CouchDB/${fname}"
      DIST=$(echo $fname | cut -d~ -f 2 | cut -d_ -f 1)
      PKGARCH=$(echo $fname | cut -d_ -f 3 | cut -d. -f 1)
      PKGVERSION=$(echo $fname | cut -d_ -f 2 | cut -d~ -f 1)
      SUFFIX=";deb.distribution=${DIST}"
      SUFFIX+=";deb.component=main"
      SUFFIX+=";deb.architecture=${PKGARCH}"
      [ -e "${UPLOAD_FAILED}" ] && break 2
      upload-job ${PKG} "${BINARY_API}/${REPO}/${RELPATH}${SUFFIX}"
    done
    for PKG in $(ls pkgs/couch/${plat}/*.rpm 2>/dev/null); do
      # Example filename: couchdb-2.3.0-1.el7.x86_64.rpm.asc
      #                   couchdb-3.3.1.1.1-1.el7.x86_64.rpm
      fname=${PKG##*/}
      REPO="${REPO_NAME}-rpm"
      DIST=$(echo $fname | cut -d- -f 3 | cut -d. -f 2)
      PKGARCH=$(echo $fname | cut -d- -f 3 | cut -d. -f 3)
      PKGVERSION=$(echo $fname | cut -d- -f 2)
      local urls="${BINARY_API}/${REPO}/${DIST}/${PKGARCH}/${fname}"
      case ${DIST} in
        el8|el9|el10)
          # Don't know if ${DIST}Server is still a thing but we had an
          # issue with it once so we're carrying it long see
          # https://github.com/apache/couchdb-pkg/issues/103 The
          # second destination is deployed by checksum
          urls+=" ${BINARY_API}/${REPO}/${DIST}Server/${PKGARCH}/${fname}"
          ;;
      esac
      [ -e "${UPLOAD_FAILED}" ] && break 2
      upload-job ${PKG} ${urls}
    done
  done
  wait
  if [ -e "${UPLOAD_FAILED}" ]; then
    rm -rf "${tmpdir}"
    echo "Oops, some uploads failed"
    exit 1
  fi
  rm -rf "${tmpdir}"
  local reindex_url="${BINARY_API}/api/deb/reindex/${REPO_NAME}-deb"
  echo "Recalculating Debian repo metadata: POST to ${reindex_url}"
  local ret="$(curl --request POST --user ${BINARY_CREDS} ${reindex_url})"
  echo "${ret}"
}

usage() {
  cat << EOF
$0 <command> [OPTIONS]

Recognized commands:
  clean                 Remove all built package artefacts.
  couch <plat> <src>    Builds CouchDB packages for <plat>.
  couch-all <src>       Builds CouchDB packages for all platforms.
  *couch-upload <plat>  Uploads the packages for <plat> to repo.
  *couch-dev-upload <plat> Upload the package for <plat> to dev repo.
  *couch-upload-all     Uploads packages for all platforms to repo
  *couch-dev-upload-all Uploads packages for all platforms to dev repo.

  <src> is either
    - a path/to/a/couchdb.tar.gz, or
    - a URL to http(s)://domain.com/to/couchdb.tar.gz

  Commands marked with * require BINARY_CREDS env var.
  Set UPLOAD_JOBS to  number of parallel uploads (default 4).

  Set CONTAINERARCH=arm64 to build a single platform for another arch (arm64).
  couch-all builds every architecture in XPLAT_ARCHES.
EOF
}


case "$1" in
  clean)
    # removes built pkgs for all platforms
    shift
    rm -rf ${SCRIPTPATH}/pkgs/js/* ${SCRIPTPATH}/pkgs/couch/*
    ;;
  couch)
    # build CouchDB pkgs for <plat>
    shift
    get-couch-tarball $2
    bootstrap-builder
    build-couch $*
    ;;
  couch-all)
    # build CouchDB pkgs for all platforms
    shift
    get-couch-tarball $1
    bootstrap-builder
    build-all-couch
    ;;
  couch-upload)
    shift
    REPO_NAME="couchdb"
    upload-couch $1
    ;;
  couch-dev-upload)
    shift
    REPO_NAME="couch-dev"
    upload-couch $1
    ;;
  couch-upload-all)
    shift
    REPO_NAME="couchdb"
    upload-couch $(ls pkgs/couch)
    ;;
  couch-dev-upload-all)
    shift
    REPO_NAME="couch-dev"
    upload-couch $(ls pkgs/couch)
    ;;
  *)
    if [[ $1 ]]; then
      echo "Unknown target $1."
      echo
    fi
    usage
    if [[ $1 ]]; then
      exit 1
    fi
    ;;
esac

exit 0
