#!/bin/sh
#
# Copyright (c) 2026 GitBench
#

test_description='transfer.advertiseCapability

A server may advertise extra capabilities set by its administrator. They
come after the server'\''s own, in config order: one line each in the
protocol v2 capability advertisement, and appended to the capability list
on the first ref line of a push (receive-pack, protocol v0). A bad value
stops the server before it writes anything.
'

. ./test-lib.sh

# The v2 capability advertisement of the repository in the current
# directory, one line per packet.
v2_caps () {
	GIT_TEST_SIDEBAND_ALL=0 test-tool serve-v2 --advertise-capabilities >out &&
	test-tool pkt-line unpack <out
}

# The capability list on receive-pack's first ref line, for the repository
# in $1, one capability per line (it follows a NUL and ends the first
# packet; test-tool pkt-line unpack would stop at the NUL).
v0_caps () {
	bench receive-pack --advertise-refs "$1" >out &&
	tr "\000" "\n" <out >lines &&
	sed -n 2p lines | tr " " "\n"
}

# Sets transfer.advertiseCapability in repository $1 to the values that
# follow, in order, for one test.
set_caps () {
	repo=$1 &&
	shift &&
	test_when_finished "bench -C $repo config --unset-all transfer.advertiseCapability" &&
	for v in "$@"
	do
		bench -C "$repo" config --add transfer.advertiseCapability "$v" || return 1
	done
}

test_expect_success 'setup' '
	bench init repo &&
	test_commit -C repo one &&
	bench init --bare empty &&
	(cd repo && v2_caps >../v2.base) &&
	v0_caps repo >v0.base &&
	v0_caps empty >v0.empty.base &&
	test_line_count -gt 2 v2.base &&
	tail -n 1 v2.base >flush &&
	echo 0000 >expect &&
	test_cmp expect flush &&
	grep "^agent=" v0.base &&
	grep "^agent=" v0.empty.base
'

test_expect_success 'v2: extra capabilities follow the built-ins, before the flush, in order' '
	set_caps repo zz=1 aa-b "c0=https://x.example/api/v1?a=b&c=d" plain &&
	sed "\$d" v2.base >expect &&
	cat >>expect <<-\EOF &&
	zz=1
	aa-b
	c0=https://x.example/api/v1?a=b&c=d
	plain
	0000
	EOF
	(cd repo && v2_caps >../actual) &&
	test_cmp expect actual
'

test_expect_success 'v2: a client still sees the built-ins and fetches' '
	set_caps repo zz=1 &&
	bench -c protocol.version=2 clone "file://$(pwd)/repo" clone-v2 &&
	bench -C repo rev-parse HEAD >expect &&
	bench -C clone-v2 rev-parse HEAD >actual &&
	test_cmp expect actual
'

test_expect_success 'v0 receive-pack: appended to the first ref line, in order' '
	set_caps repo zz=1 aa-b plain &&
	cat v0.base - >expect <<-\EOF &&
	zz=1
	aa-b
	plain
	EOF
	v0_caps repo >actual &&
	test_cmp expect actual
'

test_expect_success 'v0 receive-pack: also on an empty repository'"'"'s capabilities^{} line' '
	set_caps empty zz=1 plain &&
	cat v0.empty.base - >expect <<-\EOF &&
	zz=1
	plain
	EOF
	v0_caps empty >actual &&
	test_cmp expect actual &&
	head -n 1 lines | cut -c5- >first &&
	echo "$ZERO_OID capabilities^{}" >expect &&
	test_cmp expect first
'

test_expect_success 'v0 receive-pack: a push to a server advertising extras works' '
	set_caps empty zz=1 &&
	bench -C repo push ../empty HEAD:refs/heads/main &&
	bench -C repo rev-parse HEAD >expect &&
	bench -C empty rev-parse refs/heads/main >actual &&
	test_cmp expect actual
'

test_expect_success 'unset: nothing is added' '
	(cd repo && v2_caps >../actual) &&
	test_cmp v2.base actual &&
	v0_caps repo >actual &&
	test_cmp v0.base actual
'

for bad in "" "Upper" "a_b" "a b" "a=" "a=b c" "a=$(printf "\001")" "=1"
do
	test_expect_success "bad value '$bad' is refused before anything is written" '
		set_caps repo "$bad" &&
		(cd repo && test_must_fail test-tool serve-v2 --advertise-capabilities >../out 2>../err) &&
		test_must_be_empty out &&
		test_grep "invalid capability" err &&
		test_must_fail bench receive-pack --advertise-refs repo >out 2>err &&
		test_must_be_empty out &&
		test_grep "invalid capability" err
	'
done

test_expect_success 'a value-less setting is refused' '
	test_must_fail bench -c transfer.advertiseCapability receive-pack --advertise-refs repo >out 2>err &&
	test_must_be_empty out &&
	test_grep "transfer.advertiseCapability" err
'

test_expect_success 'a built-in name is refused, with or without a value' '
	set_caps repo agent=x &&
	(cd repo && test_must_fail test-tool serve-v2 --advertise-capabilities >../out 2>../err) &&
	test_must_be_empty out &&
	test_grep "is a built-in capability" err &&
	test_must_fail bench receive-pack --advertise-refs repo >out 2>err &&
	test_must_be_empty out &&
	test_grep "is a built-in capability" err
'

test_expect_success 'v2 refuses its own built-ins' '
	set_caps repo fetch &&
	(cd repo && test_must_fail test-tool serve-v2 --advertise-capabilities >../out 2>../err) &&
	test_must_be_empty out &&
	test_grep "is a built-in capability" err
'

test_expect_success 'receive-pack refuses its own built-ins' '
	set_caps repo report-status &&
	test_must_fail bench receive-pack --advertise-refs repo >out 2>err &&
	test_must_be_empty out &&
	test_grep "is a built-in capability" err
'

test_expect_success 'a name set twice is refused' '
	set_caps repo a=1 b a=2 &&
	test_must_fail bench receive-pack --advertise-refs repo >out 2>err &&
	test_must_be_empty out &&
	test_grep "is set twice" err &&
	(cd repo && test_must_fail test-tool serve-v2 --advertise-capabilities >../out 2>../err) &&
	test_grep "is set twice" err
'

test_expect_success 'a name that only prefixes another is not a duplicate' '
	set_caps repo a=1 a-b=2 &&
	v0_caps repo >actual &&
	tail -n 2 actual >tail &&
	printf "a=1\na-b=2\n" >expect &&
	test_cmp expect tail
'

test_done
