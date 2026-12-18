#!/bin/bash

set -e
set -x

if [ "$arch" = "" ]; then
  if [ "$(arch)" = "arm64" ]; then
    arch=arm64
  else
    arch=x86_64
  fi
fi

echo Building for architecture $arch

export "LTO_OPTS=-flto=thin"
export "LTO=1"
if [[ $1 == "--no-lto" ]]; then
    export "LTO_OPTS="
    export "LTO=0"
    shift
fi

# The dependencies must be outside of the build folder because
# the python build process ends up running a find -delete that
# happens to also delete all the static libraries that we built.
export "PREFIX=$(pwd)/../MonolithPy-Deps"
export "PYTHON_BASE=$(pwd)"
export "PKG_CONFIG_PATH=${PREFIX}/lib/pkgconfig:${PREFIX}/share/pkgconfig"
deployment_target="${MACOSX_DEPLOYMENT_TARGET:-10.13}"
if [ "$arch" = "arm64" ]; then
    deployment_major="${deployment_target%%.*}"
    if [ "$deployment_major" -lt 11 ] 2>/dev/null; then
        deployment_target=11.0
    fi
fi
export "MACOSX_DEPLOYMENT_TARGET=$deployment_target"
export "CFLAGS=-arch $arch -mmacosx-version-min=$deployment_target -I${PREFIX}/include -I${PYTHON_BASE}/Include -fPIC ${LTO_OPTS}"
export "CXXFLAGS=-arch $arch -mmacosx-version-min=$deployment_target -I${PREFIX}/include -I${PYTHON_BASE}/Include -fPIC ${LTO_OPTS}"
export "CPPFLAGS=-I${PREFIX}/include -I${PYTHON_BASE}/Include"
# Apple ld does not implement --wrap (any syntax: -wrap, -Wl,-wrap,
# -Wl,--wrap=, including -ld_classic and -ld_prime all fail with
# "unknown options: -wrap"). So on macOS we rely entirely on the
# header-macro interception in mp_embed.h: every TU that prepends
# mp_embed.h has its fopen/fread/etc. calls routed to mp_* inline
# wrappers at compile time, including libc++'s basic_filebuf::open
# template body (which is defined in the libc++ header and gets
# instantiated per-TU, calling std::fopen internally). The
# __wrap_* machinery stays #ifdef'd out at compile time: mp_embed.c
# is built without -DMP_EMBED_USE_WRAP, so __real_* are macroed to
# plain libc names and no linker rewriting is needed.
export "LDFLAGS=-arch $arch -L${PREFIX}/lib -lmp_embed -lzstd ${LTO_OPTS}"
export "CCexe_LDFLAGS=-arch $arch -L${PREFIX}/lib -lmp_embed -lzstd -I${PYTHON_BASE}/Include"

# Allow to overload the compiler used via CC environment variable
if [ "$CC" = "" ]
then
  export CC=clang
  export CXX=clang++
else
  export CXX=`echo "$CC" | sed -e 's#cc#++#'`
fi

export CC
export CXX

# Have this as a standard path. We are not yet relocatable, but that will come hopefully.
target=~/Library/MonolithPy${short_version}-$arch

if [ ! -z "$1" ]
then
  target="$1"
fi

ELEVATE=
if [ ! -w "$(dirname "$target")" ]
then
  export "ELEVATE=sudo --preserve-env=CC,CXX"
  $ELEVATE echo
fi

mkdir -p ${PREFIX}/lib
mkdir -p ${PREFIX}/include

cp Include/mp_embed.h ${PREFIX}/include/

mkdir -p dep-build

# harfbuzz (>= 9) is meson-only, so we need meson + ninja to build it. zstandard
# gives mkembeddata a zstd backend when python3 predates 3.14 (compression.zstd).
# Install them for the build user; put the user script dir first, and
# ${PREFIX}/bin (where the pkg-config we build below lands) on PATH.
python3 -m pip install --user --quiet meson ninja zstandard || python3 -m pip install --user --quiet --break-system-packages meson ninja zstandard
export PATH="$(python3 -m site --user-base)/bin:${PREFIX}/bin:$PATH"

download_file() {
  local url="$1"
  local filename="$2"
  # --fail turns HTTP 4xx/5xx into a non-zero exit (otherwise curl happily
  # writes an HTML error body and returns 0, which later makes tar barf
  # with "not in gzip format"). --retry handles transient connection
  # resets / TLS handshake glitches during the request itself. The outer
  # loop adds retries for the case where the request "succeeded" but the
  # response isn't actually a usable archive - e.g. freedesktop.org's CDN
  # intermittently returns a 200 with an error page, or a partial file
  # that hasn't finished uploading yet.
  local i
  for i in 1 2 3 4 5; do
    rm -f "$filename"
    if curl -fL --retry 3 --retry-delay 2 --retry-connrefused \
            --connect-timeout 20 --max-time 300 \
            "$url" -o "$filename"; then
      # Validate the payload: for tarballs, peek the first file. tar
      # recognises .tar/.tar.gz/.tar.xz/.tar.bz2 by magic and exits
      # non-zero if the file isn't a valid archive. For anything else
      # just check the file is non-empty.
      case "$filename" in
        *.tar.*|*.tgz|*.tbz2|*.txz)
          if tar -tf "$filename" >/dev/null 2>&1; then
            return 0
          fi
          echo "download_file: '$filename' downloaded from '$url' is not a valid tar archive (attempt $i/5), retrying."
          ;;
        *)
          if [ -s "$filename" ]; then
            return 0
          fi
          echo "download_file: '$filename' downloaded from '$url' is empty (attempt $i/5), retrying."
          ;;
      esac
    else
      echo "download_file: curl failed for '$url' (attempt $i/5), retrying."
    fi
    sleep 5
  done
  echo "Failed to download '$url' to '$filename' after 5 retries."
  return 1
}

# zstd has to be built BEFORE mp_embed.c compiles - mp_embed.c includes
# <zstd.h> and decompresses each virtual file's zstd frame on fopen. The
# same archive is also linked by the _zstd Python C extension, so the
# final binary only contains one copy of zstd's code.
(
  cd dep-build
  if [ ! -d zstd-1.5.7 ]; then
    download_file https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz zstd.tar.gz
    tar -xf zstd.tar.gz
  fi
  make -C zstd-1.5.7/lib -j$(sysctl -n hw.ncpu) libzstd.a CC="$CC"
  cp zstd-1.5.7/lib/libzstd.a ${PREFIX}/lib/
  # _zstd CPython module uses <zstd.h>, <zdict.h>, <zstd_errors.h>; copy all.
  cp zstd-1.5.7/lib/zstd.h zstd-1.5.7/lib/zstd_errors.h zstd-1.5.7/lib/zdict.h ${PREFIX}/include/
)

# Preparing embedded resources
mkdir -p Embedded/embed_data/vfs/ssl
curl -fL --retry 3 --retry-delay 2 --retry-connrefused --connect-timeout 20 --max-time 120 https://mkcert.org/generate/ | python3 -c "import sys; [sys.stdout.buffer.write(line.decode('utf-8').encode('ascii', errors='backslashreplace')) for line in sys.stdin.buffer]" > Embedded/embed_data/vfs/ssl/cert.pem
python3 Lib/mkembeddata.py Embedded Embedded/embed_data
# No -DMP_EMBED_USE_WRAP on macOS - see the LDFLAGS comment above.
$CC -c -g -o Embedded/mp_embed.o Embedded/mp_embed.c -IInclude -I${PREFIX}/include
$CC -c -o Embedded/mp_embed_data.o Embedded/mp_embed_data.c
ar rcs ${PREFIX}/lib/libmp_embed.a Embedded/mp_embed.o Embedded/mp_embed_data.o

if [ ! -h ${PREFIX}/lib64 ]; then
  ln -s lib ${PREFIX}/lib64
fi

cd dep-build

if [ ! -d ncurses-6.5 ]; then
download_file https://invisible-mirror.net/archives/ncurses/ncurses-6.5.tar.gz ncurses.tar.gz
tar -xf ncurses.tar.gz
cd ncurses-6.5
./configure --prefix=${PREFIX} --disable-shared --enable-termcap --enable-widec --enable-getcap
make -j$(sysctl -n hw.ncpu)
make install
for header in ${PREFIX}/include/ncursesw/*; do
    ln -s ncursesw/$(basename $header) ${PREFIX}/include/;
done
cd ..
fi

if [ ! -d editline-2.1.0 ]; then
download_file https://github.com/troglobit/editline/releases/download/2.1.0/editline-2.1.0.tar.gz editline.tar.gz
tar -xf editline.tar.gz
cd editline-2.1.0
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d sqlite-autoconf-3540100 ]; then
download_file https://sqlite.org/2026/sqlite-autoconf-3540100.tar.gz sqlite.tar.gz
tar -xf sqlite.tar.gz
cd sqlite-autoconf-3540100
export "CFLAGS_bak=$CFLAGS"
export "CPPFLAGS_bak=$CPPFLAGS"
export "CFLAGS=$CFLAGS -DSQLITE_ENABLE_COLUMN_METADATA"
export "CPPFLAGS=$CPPFLAGS -DSQLITE_ENABLE_COLUMN_METADATA"
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
export "CFLAGS=$CFLAGS_bak"
export "CPPFLAGS=$CPPFLAGS_bak"
cd ..
fi

if [ ! -d openssl-3.5.9 ]; then
download_file https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz openssl.tar.gz
tar -xf openssl.tar.gz
cd openssl-3.5.9
export "CPPINCLUDES=$PYTHON_BASE/Include"
./Configure --prefix=${PREFIX} --libdir=lib darwin64-$arch enable-ec_nistp_64_gcc_128 no-shared no-tests --openssldir=/vfs/ssl
find . \( -iname '*.h.in' -o -iname '*.h' -o -iname '*.c' -o -iname '*.cpp' -o -iname '*.cxx' \) | xargs sed -i '' '1s/^/#include "mp_embed.h"\n\'$'\n/g'
#make depend all -j$(sysctl -n hw.ncpu)
make install_dev -j$(sysctl -n hw.ncpu)
unset CPPINCLUDES
cd ..
fi

if [ ! -d bzip2-bzip2-1.0.8 ]; then
download_file https://gitlab.com/bzip2/bzip2/-/archive/bzip2-1.0.8/bzip2-bzip2-1.0.8.tar.gz bzip2.tar.gz
tar -xf bzip2.tar.gz
cd bzip2-bzip2-1.0.8
make install "PREFIX=$PREFIX" -j$(sysctl -n hw.ncpu)
cd ..
fi

if [ ! -d xz-5.8.1 ]; then
download_file https://github.com/tukaani-project/xz/releases/download/v5.8.1/xz-5.8.1.tar.gz xz.tar.gz
tar -xf xz.tar.gz
cd xz-5.8.1
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d libffi-3.7.1 ]; then
download_file https://github.com/libffi/libffi/releases/download/v3.7.1/libffi-3.7.1.tar.gz libffi.tar.gz
tar -xf libffi.tar.gz
cd libffi-3.7.1
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d zlib-1.4 ]; then
download_file https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz zlib.tar.gz
tar -xf zlib.tar.gz
cd zlib-1.4
./configure --prefix=${PREFIX} --static
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d libxcrypt-4.5.2 ]; then
download_file https://github.com/besser82/libxcrypt/releases/download/v4.5.2/libxcrypt-4.5.2.tar.xz libxcrypt.tar.xz
tar -xf libxcrypt.tar.xz
cd libxcrypt-4.5.2
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d libpng-1.6.59 ]; then
download_file http://downloads.sourceforge.net/project/libpng/libpng16/1.6.59/libpng-1.6.59.tar.xz libpng.tar.gz
tar -xf libpng.tar.gz
cd libpng-1.6.59
./configure --prefix=${PREFIX} --disable-shared --with-zlib-prefix=${PREFIX}
make pnglibconf.h
find . \( -iname '*.h.in' -o -iname '*.h' -o -iname '*.c' -o -iname '*.cpp' -o -iname '*.cxx' \) | xargs sed -i '' '1s/^/#include "mp_embed.h"\n\'$'\n/g'
sed -i '' -e 's/define PNG_ZLIB_VERNUM 0x[0-9a-z][0-9a-z][0-9a-z][0-9a-z]/define PNG_ZLIB_VERNUM 0/g' pnglibconf.h
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

# pkgconf provides the pkg-config that harfbuzz's meson build uses to find
# freetype. macOS ships no pkg-config, so build it from source.
if [ ! -x ${PREFIX}/bin/pkg-config ]; then
download_file https://github.com/pkgconf/pkgconf/releases/download/pkgconf-3.0.10/pkgconf-3.0.10.tar.xz pkgconf.tar.xz
tar -xf pkgconf.tar.xz
cd pkgconf-3.0.10
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
ln -sf pkgconf ${PREFIX}/bin/pkg-config
cd ..
fi

if [ ! -d harfbuzz-15.1.0 ]; then
download_file https://github.com/harfbuzz/harfbuzz/releases/download/15.1.0/harfbuzz-15.1.0.tar.xz harfbuzz.tar.gz
tar -xf harfbuzz.tar.gz
cd harfbuzz-15.1.0
find . \( -iname '*.h.in' -o -iname '*.h' -o -iname '*.c' -o -iname '*.cpp' -o -iname '*.cxx' \) | xargs sed -i '' '1s/^/#include "mp_embed.h"\n\'$'\n/g'
# harfbuzz >= 9 dropped autotools and is meson-only. Build a static lib with
# freetype disabled on this first pass (freetype is built next, then harfbuzz
# is rebuilt with freetype enabled). meson finds freetype via pkg-config.
meson setup build-pass1 --prefix=${PREFIX} --libdir=lib --default-library=static --buildtype=release -Dfreetype=disabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dicu=disabled
meson install -C build-pass1
cd ..
fi

if [ ! -d freetype-2.15.0 ]; then
download_file http://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz freetype.tar.gz
tar -xf freetype.tar.gz
cd freetype-2.15.0
find . \( -iname '*.h.in' -o -iname '*.h' -o -iname '*.c' -o -iname '*.cpp' -o -iname '*.cxx' \) | xargs sed -i '' '1s/^/#include "mp_embed.h"\n\'$'\n/g'
# 2.15 enables its HVF driver whenever the SDK has hvf/Scaler.h; it then needs
# Apple's libhvf.dylib (macOS 15.4+, above our deployment target) in every
# consumer's link. configure has no switch for it, so answer the check "no".
./configure --prefix=${PREFIX} --disable-shared --with-brotli=no ac_cv_header_hvf_Scaler_h=no
make -j$(sysctl -n hw.ncpu)
make install
cd ..

cd harfbuzz-15.1.0
# Rebuild harfbuzz now that freetype is installed (found via pkg-config).
meson setup build-pass2 --prefix=${PREFIX} --libdir=lib --default-library=static --buildtype=release -Dfreetype=enabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dicu=disabled
meson install -C build-pass2
cd ..
fi

if [ ! -d tcl8.6.18 ]; then
download_file http://downloads.sourceforge.net/project/tcl/Tcl/8.6.18/tcl8.6.18-src.tar.gz tcl.tar.gz
tar -xf tcl.tar.gz
cd tcl8.6.18
rm -rf pkgs/tdbc* pkgs/sqlite*
cd unix
./configure --prefix=${PREFIX} --enable-shared=no --enable-threads
make -j$(sysctl -n hw.ncpu)
make install
cd ../..
fi

if [ ! -d expat-2.11.0 ]; then
download_file https://github.com/libexpat/libexpat/releases/download/R_2_11_0/expat-2.11.0.tar.gz expat.tar.gz
tar -xf expat.tar.gz
cd expat-2.11.0
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d tk8.6.18 ]; then
download_file http://downloads.sourceforge.net/project/tcl/Tcl/8.6.18/tk8.6.18-src.tar.gz tk.tar.gz
tar -xf tk.tar.gz
cd tk8.6.18/unix
./configure --prefix=${PREFIX} --enable-shared=no --enable-threads --with-tcl=${PREFIX}/lib --enable-aqua
make -j$(sysctl -n hw.ncpu)
make install
cd ../..
fi

if [ ! -d mpdecimal-4.0.1 ]; then
download_file https://www.bytereef.org/software/mpdecimal/releases/mpdecimal-4.0.1.tar.gz mpdecimal.tar.gz
tar -xf mpdecimal.tar.gz
cd mpdecimal-4.0.1
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

if [ ! -d libb2-0.98.1 ]; then
download_file https://github.com/BLAKE2/libb2/releases/download/v0.98.1/libb2-0.98.1.tar.gz libb2.tar.gz
tar -xf libb2.tar.gz
cd libb2-0.98.1
./configure --prefix=${PREFIX} --disable-shared
make -j$(sysctl -n hw.ncpu)
make install
cd ..
fi

cd ..



long_version=$(git branch --show-current 2>/dev/null || git symbolic-ref --short HEAD)
long_version=$(echo $long_version | sed -e 's#-.*##')
short_version=$(echo $long_version | sed -e 's#\.##')

cp Modules/Setup.macos Modules/Setup

export "LDFLAGS=-L${PREFIX}/lib"

if [[ "$LTO" == "1" ]]; then
    LTO_BUILD_OPT=--with-lto
fi

./configure "--prefix=$target" --disable-shared --enable-ipv6 --enable-unicode=ucs4 \
  --enable-optimizations $LTO_BUILD_OPT --with-computed-gotos --with-fpectl --without-readline \
  --with-system-expat --with-system-libmpdec \
  CC="$CC" \
  CXX="$CXX" \
  CFLAGS="-g $CFLAGS" \
  LDFLAGS="-arch $arch -g -Xlinker $LDFLAGS ${LTO_OPTS}" \
  LIBS="-lffi -lbz2 -lsqlite3 -llzma -lmp_embed -lssl -lcrypto -lz " \
  PROFILE_TASK='-m test --pgo -x test_json ' \
  MODULE_BUILDTYPE=static \
  ax_cv_c_float_words_bigendian=no \
  "___ORIG_DEPS_PREFIX=${PREFIX}___"

make -j $(sysctl -n hw.ncpu) \
        profile-opt

# Delayed deletion of old installation, to avoid having it not there for testing purposes
# while compiling, which is slow due to PGO beign applied.
# ENSUREPIP=no because make install's built-in ensurepip runs ./python.exe (not
# yet installed); ./python.exe -m ensurepip imports Lib/pip.py (our wrapper)
# which imports __mp__ → wheel, and wheel isn't present yet. We run ensurepip
# ourselves a few lines below against the INSTALLED interpreter with pip.py
# temporarily renamed, which sidesteps the import cycle.
$ELEVATE rm -rf "$target" && $ELEVATE make libinstall install ENSUREPIP=no

rm pybuilddir.txt

# Some things use the existence of this folder as an anchor so lets make sure it exists.
$ELEVATE mkdir -p "$target/lib/python${long_version}/lib-dynload"
$ELEVATE touch "$target/lib/python${long_version}/lib-dynload/.empty"

# Make sure to have pip installed.
$ELEVATE mv "$target/lib/python${long_version}/pip.py" "$target/lib/python${long_version}/pip.py.bak" && \
    $ELEVATE "$target/bin/python${long_version}" -m ensurepip && \
    $ELEVATE mv "$target/lib/python${long_version}/pip.py.bak" "$target/lib/python${long_version}/pip.py"

# Copy embedded data
$ELEVATE mv ${PREFIX}/lib/libmp_embed.a "$target/lib/libmp_embed.a"

$ELEVATE cp -v Modules/_hacl/libHacl_Hash_SHA2.a "$target/lib/"
$ELEVATE cp -v Modules/_hacl/libHacl_Hash_BLAKE2.a "$target/lib/"
$ELEVATE cp -v Modules/_hacl/libHacl_HMAC.a "$target/lib/"

$ELEVATE mkdir -p "$target/Embedded"
# The object file usually gets deleted during the build, so make sure to recompile here just in case.
rm -f Embedded/mp_embed.o
$CC -c -g -o Embedded/mp_embed.o Embedded/mp_embed.c -IInclude -I${PREFIX}/include
$ELEVATE cp -r "Embedded/mp_embed.o" "$target/Embedded/"
$ELEVATE cp -r "Embedded/embed_data" "$target/Embedded/"

# Copy over the compiled dependencies.
$ELEVATE mkdir -p "$target/dependency_libs"
$ELEVATE cp -r "$(pwd)/../MonolithPy-Deps" "$target/dependency_libs/base"

find "$target" \( -iname '*.la' -o -iname '*.pc' -o -iname '__pycache__' -o -iname 'link.json' \) | xargs $ELEVATE rm -rf

$ELEVATE "$target/bin/python${long_version}" -m rebuildpython
