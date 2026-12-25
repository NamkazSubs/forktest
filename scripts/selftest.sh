#!/usr/bin/env bash
# Sanity check: forktest must classify a set of deliberately broken tests exactly like PHPUnit does.
# usage: scripts/selftest.sh [path/to/vendor/autoload.php]   (needs phpunit/phpunit 7 and mockery installed there)
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
BOOT="${1:-$HERE/vendor/autoload.php}"
FIX="$HERE/tests/fixtures/ControlTest.php"
fail=0

check() { # label, expected, actual
  if [[ "$3" == *"$2"* ]]; then echo "ok    $1"; else echo "FAIL  $1"; echo "      expected: $2"; echo "      actual:   $3"; fail=1; fi
}

iso=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" "$FIX" 2>/dev/null | grep -a '^Tests:')
check "isolated mode matches PHPUnit" "Tests: 13, Assertions: 8, Errors: 4, Failures: 2, Skipped: 1, Incomplete: 1." "$iso"

fast=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" --fast "$FIX" 2>/dev/null | grep -a '^Tests:')
check "--fast shows the documented state leak (one extra failure)" "Tests: 13, Assertions: 8, Errors: 4, Failures: 3, Skipped: 1, Incomplete: 1." "$fast"

one=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" --filter testPassing "$FIX" 2>/dev/null | grep -a '^Tests:')
check "--filter selects a single test" "Tests: 1, Assertions: 1." "$one"

php "$HERE/bin/forktest" --bootstrap "$BOOT" "$FIX" >/dev/null 2>&1; rc=$?
check "exit code is 1 when tests fail" "1" "$rc"

grp=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" --group marked "$FIX" 2>/dev/null | grep -a '^Tests:')
check "--group selects only tagged tests" "Tests: 1, Assertions: 1." "$grp"

exc=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" --exclude-group marked "$FIX" 2>/dev/null | grep -a '^Tests:')
check "--exclude-group skips tagged tests" "Tests: 12," "$exc"

stp=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" -j1 --stop-on-failure "$FIX" 2>/dev/null | grep -a '^Stopped')
check "--stop-on-failure stops early" "Stopped at the first failure" "$stp"

JX="$(mktemp)"; trap 'rm -f "$JX"' EXIT
php "$HERE/bin/forktest" --bootstrap "$BOOT" --log-junit "$JX" "$FIX" >/dev/null 2>&1
jx=$(php -r '$x = @simplexml_load_file($argv[1]); if (!$x) { echo "invalid"; exit; } $s = $x->testsuite; echo "tests=$s[tests] errors=$s[errors] failures=$s[failures] skipped=$s[skipped] cases=" . count($x->xpath("//testcase"));' "$JX")
check "--log-junit writes valid XML with the same totals" "tests=13 errors=4 failures=2 skipped=2 cases=13" "$jx"

start=$(date +%s)
slow=$(php "$HERE/bin/forktest" --bootstrap "$BOOT" --timeout 1 "$HERE/tests/fixtures/SlowTest.php" 2>/dev/null | grep -a '^Tests:')
took=$(( $(date +%s) - start ))
check "--timeout kills a hanging test" "Tests: 2, Assertions: 1, Errors: 1." "$slow"
if [ "$took" -lt 15 ]; then echo "ok    --timeout returned in ${took}s (test sleeps 30s)"; else echo "FAIL  --timeout took ${took}s"; fail=1; fi

# --- workers, isolation and process cleanup ------------------------------------------------------------------
BASE="$(mktemp -d)"; TMP="$BASE"; trap 'rm -rf "$BASE"; rm -f "$JX"' EXIT
W="$TMP/workers"; mkdir -p "$W"
ftb() { php "$HERE/bin/forktest" --bootstrap "$BOOT" "$@"; }
gone() { # label, pattern: no process whose command line contains pattern may be left
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$2" >/dev/null || { echo "ok    $1"; return; }; sleep 0.2; done
  echo "FAIL  $1"; pgrep -fl "$2"; pkill -9 -f "$2"; fail=1
}

cores=$(getconf _NPROCESSORS_ONLN)
head=$(ftb --filter testPassing "$FIX" 2>&1 >/dev/null)
check "the default number of workers is the number of cores" "| $cores workers |" "$head"

cat > "$W/ManyTest.php" <<'PHP'
<?php
file_put_contents(getenv('FT_LOADS'), "x\n", FILE_APPEND);
class ManyTest extends \PHPUnit\Framework\TestCase {
    public static $n = 0;
    public function prov() { return array_map(function ($i) { return [$i]; }, range(1, 60)); }
    /** @dataProvider prov */
    public function testMany($i) {
        file_put_contents(getenv('FT_PIDS'), getmypid() . "\n", FILE_APPEND);
        $this->assertSame(1, ++self::$n);
    }
}
PHP
many=$(FT_LOADS="$TMP/loads" FT_PIDS="$TMP/pids" ftb -j2 "$W/ManyTest.php" 2>/dev/null | grep -a '^Tests:')
check "tests that share a worker do not share state" "Tests: 60, Assertions: 60." "$many"
check "every test has its own process" "60" "$(sort -u "$TMP/pids" | wc -l | tr -d ' ')"
loads=$(wc -l < "$TMP/loads" | tr -d ' ')
if [ "$loads" -lt 30 ]; then echo "ok    the test file is loaded once per chunk ($loads loads for 60 tests)"; else echo "FAIL  the test file was loaded $loads times for 60 tests"; fail=1; fi

cat > "$W/DiesTest.php" <<'PHP'
<?php
class DiesTest extends \PHPUnit\Framework\TestCase {
    public function testBefore() { $this->assertTrue(true); }
    public function testKilled() { posix_kill(getmypid(), SIGKILL); }
    public function testExits() { exit(0); }
    public function testAfter() { $this->assertTrue(true); }
}
PHP
start=$(date +%s)
dies=$(ftb -j1 "$W/DiesTest.php" 2>/dev/null | grep -a '^Tests:')
check "a test that dies is one error and its neighbours still run" "Tests: 4, Assertions: 2, Errors: 2." "$dies"
dfast=$(ftb -j1 --fast "$W/DiesTest.php" 2>/dev/null | grep -a '^Tests:')
check "--fast re-runs the tests of a worker that died" "Tests: 4, Assertions: 2, Errors: 2." "$dfast"
took=$(( $(date +%s) - start ))
if [ "$took" -lt 30 ]; then echo "ok    dying tests do not stall the run (${took}s)"; else echo "FAIL  dying tests stalled the run for ${took}s"; fail=1; fi

# the alias: marker makes --fast isolate this file per test; the hanging test also starts a process of its own
cat > "$W/HangTest.php" <<'PHP'
<?php
class HangTest extends \PHPUnit\Framework\TestCase {
    const MARK = 'alias:x';
    public function testA() { $this->assertTrue(true); }
    public function testHang() { exec('sleep 30.0' . getenv('FT_MARK')); }
    public function testC() { $this->assertTrue(true); }
}
PHP
for mode in "" "--fast"; do
  start=$(date +%s)
  hang=$(FT_MARK=$$ ftb -j1 $mode --timeout 1 "$W/HangTest.php" 2>/dev/null | grep -a '^Tests:')
  took=$(( $(date +%s) - start ))
  check "timeout ${mode:-isolated}: only the hanging test is an error" "Tests: 3, Assertions: 2, Errors: 1." "$hang"
  if [ "$took" -lt 5 ]; then echo "ok    timeout ${mode:-isolated}: returned in ${took}s"; else echo "FAIL  timeout ${mode:-isolated}: took ${took}s"; fail=1; fi
  gone "timeout ${mode:-isolated}: no test process is left behind" "$W/HangTest.php"
  gone "timeout ${mode:-isolated}: no process started by the test is left behind" "sleep 30.0$$"
done

for sig in INT TERM; do
  FT_MARK=$$ php "$HERE/bin/forktest" --bootstrap "$BOOT" "$W/HangTest.php" >/dev/null 2>&1 & pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do pgrep -f "sleep 30.0$$" >/dev/null && break; sleep 0.2; done
  kill -$sig $pid; wait $pid 2>/dev/null; rc=$?
  check "SIG$sig ends the run" "$([ $sig = INT ] && echo 130 || echo 143)" "$rc"
  gone "SIG$sig leaves no process behind" "sleep 30.0$$"
done

cat > "$W/LoadTest.php" <<'PHP'
<?php
sleep(1);
class LoadTest extends \PHPUnit\Framework\TestCase { public function testLoad() { $this->assertTrue(true); } }
PHP
secs=$(ftb "$W/LoadTest.php" 2>/dev/null | sed -n 's/^Time: \([0-9]*\).*/\1/p')
if [ "${secs:-0}" -ge 2 ]; then echo "ok    Time includes discovery"; else echo "FAIL  Time does not include discovery (${secs}s)"; fail=1; fi

if php -r 'exit(function_exists("xdebug_info") ? 0 : 1);'; then
  cat > "$W/XdebugTest.php" <<'PHP'
<?php
class XdebugTest extends \PHPUnit\Framework\TestCase {
    public function testMode() { $this->assertSame(getenv('FT_WANT'), implode(',', xdebug_info('mode'))); }
}
PHP
  # turn Xdebug on through an extra ini directory: setting XDEBUG_MODE would count as the user's choice
  mkdir "$TMP/ini"; echo "xdebug.mode=develop" > "$TMP/ini/zz.ini"
  x1=$(env -u XDEBUG_MODE PHP_INI_SCAN_DIR=":$TMP/ini" FT_WANT= php "$HERE/bin/forktest" --bootstrap "$BOOT" "$W/XdebugTest.php" 2>/dev/null | grep -a '^Tests:')
  check "Xdebug is switched off by default" "Tests: 1, Assertions: 1." "$x1"
  x2=$(XDEBUG_MODE=develop FT_WANT=develop ftb "$W/XdebugTest.php" 2>/dev/null | grep -a '^Tests:')
  check "XDEBUG_MODE is respected" "Tests: 1, Assertions: 1." "$x2"
else
  echo "skip  Xdebug checks (Xdebug 3.1 or newer is not loaded)"
fi

# --- impact selection, in a throwaway git repo -------------------------------------------------------------
TMP="$BASE/impact"
mkdir -p "$TMP/src" "$TMP/tests"
cat > "$TMP/src/Calc.php" <<'PHP'
<?php
class Calc { public function add($a, $b) { return $a + $b; } }
PHP
cat > "$TMP/tests/CalcTest.php" <<'PHP'
<?php
require_once __DIR__ . '/../src/Calc.php';
class CalcTest extends \PHPUnit\Framework\TestCase { public function testAdd() { $this->assertSame(3, (new Calc)->add(1, 2)); } }
PHP
cat > "$TMP/tests/OtherTest.php" <<'PHP'
<?php
class OtherTest extends \PHPUnit\Framework\TestCase { public function testOther() { $this->assertTrue(true); } }
PHP
cat > "$TMP/phpunit.xml" <<XML
<phpunit bootstrap="$BOOT"><testsuites><testsuite name="t"><directory suffix="Test.php">tests</directory></testsuite></testsuites></phpunit>
XML
echo "docs" > "$TMP/README.txt"
( cd "$TMP" && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm base )
( cd "$TMP" && php "$HERE/bin/forktest" --record-map .forktest/map.json >/dev/null 2>&1 )
ft() { ( cd "$TMP" && php "$HERE/bin/forktest" "$@" 2>&1 ); }

echo "// touched" >> "$TMP/src/Calc.php"
sel=$(ft --changed --since HEAD --list | grep -a '^ - ')
check "impact: a changed source file selects only the test that loads it" " - CalcTest::testAdd" "$sel"
[[ "$sel" != *OtherTest* ]] && echo "ok    impact: the unrelated test is not selected" || { echo "FAIL  impact: OtherTest was selected"; fail=1; }
( cd "$TMP" && git checkout -q -- src/Calc.php )

echo "more docs" >> "$TMP/README.txt"
none=$(ft --changed --since HEAD)
check "impact: a docs-only change selects nothing" "No test files are affected" "$none"
( cd "$TMP" && git checkout -q -- README.txt )

echo '{}' > "$TMP/composer.json"
all=$(ft --changed --since HEAD)
check "impact: composer.json selects everything" "selected 2 of 2 test files (ALL: composer.json changed)" "$all"
rm -f "$TMP/composer.json"

cat > "$TMP/tests/NewTest.php" <<'PHP'
<?php
class NewTest extends \PHPUnit\Framework\TestCase { public function testNew() { $this->assertTrue(true); } }
PHP
new=$(ft --changed --since HEAD --list | grep -a '^ - ')
check "impact: a test file that is not in the map is always selected" " - NewTest::testNew" "$new"
rm -f "$TMP/tests/NewTest.php"

rc=$(cd "$TMP" && php "$HERE/bin/forktest" --record-map .forktest/m2.json --filter x >/dev/null 2>&1; echo $?)
check "--record-map refuses partial runs" "2" "$rc"

exit $fail
