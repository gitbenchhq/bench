#!/bin/sh
#
# Copyright (c) 2026 GitBench
#

test_description='bench.externalChunks and the receive limits

A repository with bench.externalChunks may keep the chunks of multi-chunk
manifests elsewhere: receive-pack, index-pack --strict and fsck do not
require them, while every other object, the chunks of single-chunk
manifests included, is still required. A .benchattributes or
.benchmodules stored in several chunks must come with its chunks, so its
content can be checked. Also: the receive limits (object sizes, inflated
bytes, command lines), the refusal of a push certificate that was not
offered, and bench'"'"'s own .bench directory under every spelling.
'

. ./test-lib.sh

# Make a repository with small chunks: $1 is its name.
new_repo () {
	bench init -q "$1" &&
	bench -C "$1" config chunk.minSize 65536 &&
	bench -C "$1" config chunk.targetSize 65536 &&
	bench -C "$1" config chunk.maxSize 262144
}

# Make a bare repository that receives pushes: $1 is its name, $2 the
# value of receive.fsckObjects. Every push stays a pack (index-pack), as
# on a server that keeps them; a test that wants unpack-objects lowers it.
new_server () {
	rm -rf "$1" &&
	bench init -q --bare "$1" &&
	bench -C "$1" config bench.externalChunks true &&
	bench -C "$1" config receive.fsckObjects "$2" &&
	bench -C "$1" config receive.unpackLimit 1
}

# The chunks of the multi-chunk manifests among the objects on stdin
# (one "<oid> [<path>]" per line), sorted.
multi_chunks () {
	cut -d" " -f1 >mc-all &&
	for m in $(bench -C src cat-file --batch-check="%(objectname) %(objecttype)" <mc-all |
		   sed -n "s/ manifest$//p")
	do
		bench -C src cat-file manifest $m >mc-m &&
		if test "$(sed -n 4p mc-m)" -gt 1
		then
			sed 1,4d mc-m | cut -d" " -f1 || return 1
		fi
	done | sort -u
}

# Push to server $1 the update of ref $2 to $3 from src, sending the
# objects listed in file $4 (one oid per line). Further arguments are
# extra lines sent before the flush. The result is in "out" and "err";
# whether the push was taken is checked on the server's refs.
push_objects () {
	server=$1 ref=$2 new=$3 list=$4 &&
	shift 4 &&
	old=$(bench -C "$server" rev-parse --verify -q "$ref" || test_oid zero) &&
	fmt=$(bench -C src rev-parse --show-object-format) &&
	{
		echo "$old $new ${ref}Qreport-status object-format=$fmt" &&
		for line in "$@"
		do
			echo "$line" || return 1
		done &&
		echo 0000
	} >push.in &&
	test-tool pkt-line pack <push.in >push.q &&
	q_to_nul <push.q >push.pkt &&
	bench -C src pack-objects --stdout <"$list" >push.pack &&
	cat push.pkt push.pack >push.stream &&
	bench receive-pack "$server" <push.stream >out 2>err || :
}

# Was ref $2 of server $1 set to $3?
ref_is () {
	test "$(bench -C "$1" rev-parse --verify -q "$2")" = "$3"
}

test_expect_success 'setup: a file of one chunk and one of many' '
	new_repo src &&
	(
		cd src &&
		echo hello >small &&
		test-tool genrandom big 1048576 >big &&
		bench add small big &&
		bench commit -q -m one
	) &&
	c1=$(bench -C src rev-parse HEAD) &&
	bench -C src rev-list --objects $c1 >objs1 &&
	multi_chunks <objs1 >chunks1 &&
	test_line_count -gt 1 chunks1 &&
	cut -d" " -f1 objs1 | grep -v -F -f chunks1 >keep1 &&
	test_line_count -lt $(wc -l <objs1) keep1
'

for fsck in true false
do
	test_expect_success "push without multi-chunk chunks is accepted (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		push_objects srv refs/heads/main $c1 keep1 &&
		ref_is srv refs/heads/main $c1 &&
		bench -C srv fsck --connectivity-only 2>err &&
		test_grep ! "cannot be read\|dangling" err &&
		bench -C srv fsck
	'

	test_expect_success "without the setting it is refused (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		bench -C srv config bench.externalChunks false &&
		push_objects srv refs/heads/main $c1 keep1 &&
		! ref_is srv refs/heads/main $c1
	'

	test_expect_success "the chunks may also come in the pack (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		cut -d" " -f1 objs1 >all1 &&
		push_objects srv refs/heads/main $c1 all1 &&
		ref_is srv refs/heads/main $c1
	'

	test_expect_success "a missing single-chunk blob is refused (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		small=$(bench -C src cat-file manifest $c1:small | sed -n 5p | cut -d" " -f1) &&
		grep -v $small keep1 >keep &&
		push_objects srv refs/heads/main $c1 keep &&
		! ref_is srv refs/heads/main $c1
	'

	test_expect_success "a missing manifest is refused (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		grep -v $(bench -C src rev-parse $c1:big) keep1 >keep &&
		push_objects srv refs/heads/main $c1 keep &&
		! ref_is srv refs/heads/main $c1
	'

	test_expect_success "a missing tree is refused (fsckObjects=$fsck)" '
		new_server srv $fsck &&
		grep -v $(bench -C src rev-parse $c1^{tree}) keep1 >keep &&
		push_objects srv refs/heads/main $c1 keep &&
		! ref_is srv refs/heads/main $c1
	'

	test_expect_success "a missing commit is refused (fsckObjects=$fsck)" '
		test_when_finished "bench -C src reset -q --hard $c1" &&
		new_server srv $fsck &&
		(
			cd src &&
			echo two >two &&
			bench add two &&
			bench commit -q -m two
		) &&
		c2=$(bench -C src rev-parse HEAD) &&
		bench -C src rev-list --objects $c2 | cut -d" " -f1 |
			grep -v -F -f chunks1 | grep -v $c1 >keep &&
		push_objects srv refs/heads/main $c2 keep &&
		! ref_is srv refs/heads/main $c2
	'
done

# A one-chunk file whose chunk is also a chunk of the multi-chunk file:
# its chunk is required, wherever the other manifest is.
test_expect_success 'setup: a one-chunk file sharing a chunk with "big"' '
	first=$(bench -C src cat-file manifest $c1:big | sed -n 5p | cut -d" " -f1) &&
	(
		cd src &&
		bench cat-file blob $first >part &&
		bench add part &&
		bench commit -q -m part &&
		test "$(bench cat-file manifest HEAD:part | sed -n 4p)" = 1 &&
		test "$(bench cat-file manifest HEAD:part | sed -n 5p | cut -d" " -f1)" = $first
	) &&
	cpart=$(bench -C src rev-parse HEAD)
'

# The other order: a history where the one-chunk file comes first ($cs)
# and the multi-chunk file sharing its chunk after ($csm).
test_expect_success 'setup: the one-chunk file first, the multi-chunk file after' '
	branch=$(bench -C src symbolic-ref --short HEAD) &&
	test_when_finished "bench -C src checkout -q -f $branch" &&
	(
		cd src &&
		bench checkout -q --orphan sfirst &&
		bench rm -q -r --cached . &&
		bench add part &&
		bench commit -q -m s-only &&
		bench add big &&
		bench commit -q -m s-then-m
	) &&
	cs=$(bench -C src rev-parse sfirst^) &&
	csm=$(bench -C src rev-parse sfirst) &&
	test $(bench -C src rev-parse $csm:big) = $(bench -C src rev-parse $c1:big)
'

# Every order of a chunk shared by a one-chunk manifest (S) and a
# multi-chunk one (M), on both receive paths (index-pack, unpack-objects):
# the chunk is required exactly when S is new and does not have it stored.
for fsck in true false
do
for limit in 1 100
do
	test_expect_success "S and M in one push: the shared chunk is required (fsckObjects=$fsck, unpackLimit=$limit)" '
		new_server srv $fsck &&
		bench -C srv config receive.unpackLimit $limit &&
		bench -C src rev-list --objects $cpart | cut -d" " -f1 |
			grep -v -F -f chunks1 >keep &&
		push_objects srv refs/heads/main $cpart keep &&
		! ref_is srv refs/heads/main $cpart &&
		echo $first >>keep &&
		push_objects srv refs/heads/main $cpart keep &&
		ref_is srv refs/heads/main $cpart &&
		bench -C srv fsck --connectivity-only 2>err &&
		test_grep ! "cannot be read" err
	'

	test_expect_success "M stored, S pushed: the shared chunk is required (fsckObjects=$fsck, unpackLimit=$limit)" '
		new_server srv $fsck &&
		bench -C srv config receive.unpackLimit $limit &&
		push_objects srv refs/heads/main $c1 keep1 &&
		ref_is srv refs/heads/main $c1 &&
		bench -C src rev-list --objects $cpart --not $c1 | cut -d" " -f1 >keep &&
		! grep $first keep &&
		push_objects srv refs/heads/main $cpart keep &&
		! ref_is srv refs/heads/main $cpart &&
		echo $first >>keep &&
		push_objects srv refs/heads/main $cpart keep &&
		ref_is srv refs/heads/main $cpart &&
		bench -C srv fsck --connectivity-only 2>err &&
		test_grep ! "cannot be read" err
	'

	test_expect_success "S stored, then M pushed without its chunks is accepted (fsckObjects=$fsck, unpackLimit=$limit)" '
		new_server srv $fsck &&
		bench -C srv config receive.unpackLimit $limit &&
		bench -C src rev-list --objects $cs | cut -d" " -f1 >keep &&
		grep $first keep &&
		push_objects srv refs/heads/main $cs keep &&
		ref_is srv refs/heads/main $cs &&
		bench -C src rev-list --objects $csm --not $cs | cut -d" " -f1 |
			grep -v -F -f chunks1 >keep &&
		push_objects srv refs/heads/main $csm keep &&
		ref_is srv refs/heads/main $csm &&
		bench -C srv fsck --connectivity-only 2>err &&
		test_grep ! "cannot be read" err
	'
done
done

test_expect_success 'rev-list --exclude-external-chunks lists no multi-chunk chunk' '
	bench -C src rev-list --objects --exclude-external-chunks $c1 |
		cut -d" " -f1 >listed &&
	! grep -F -f chunks1 listed &&
	grep $(bench -C src rev-parse $c1:big) listed &&
	grep $(bench -C src cat-file manifest $c1:small | sed -n 5p | cut -d" " -f1) listed
'

for limit in 1 100
do
test_expect_success "a manifest whose count lies is refused (unpackLimit=$limit)" '
	new_server srv true &&
	bench -C srv config receive.unpackLimit $limit &&
	small=$(bench -C src cat-file manifest $c1:small | sed -n 5p) &&
	smalloid=$(echo "$small" | cut -d" " -f1) &&
	size=$(echo "$small" | cut -d" " -f2) &&
	for lie in "2 $small" "0 $small" "1 $small
$small"
	do
		count=${lie%% *} &&
		lines=${lie#* } &&
		printf "1\n%s\n%s\n%s\n%s\n" $size $smalloid $count "$lines" |
			bench -C src hash-object -t manifest --literally -w --stdin >m &&
		tree=$(printf "110644 manifest %s\tf\n" $(cat m) | bench -C src mktree) &&
		commit=$(bench -C src commit-tree -m lie $tree) &&
		printf "%s\n" $commit $tree $(cat m) $smalloid >keep &&
		push_objects srv refs/heads/lie $commit keep &&
		! ref_is srv refs/heads/lie $commit &&
		test_grep "manifest" err || return 1
	done
'
done

# A .benchattributes of several chunks: random lines, 1 MiB.
make_attributes () {
	test-tool genrandom "$1" 600000 | od -An -tx1 -v |
		tr -d " " | sed "s/$/ text/"
}

test_expect_success 'setup: a multi-chunk .benchattributes' '
	(
		cd src &&
		make_attributes attr >.benchattributes &&
		bench add .benchattributes &&
		bench commit -q -m attributes &&
		test "$(bench cat-file manifest HEAD:.benchattributes | sed -n 4p)" -gt 1
	) &&
	cattr=$(bench -C src rev-parse HEAD) &&
	bench -C src rev-list --objects --exclude-external-chunks $cattr |
		cut -d" " -f1 >attrkeep &&
	bench -C src cat-file manifest $cattr:.benchattributes | sed 1,4d |
		cut -d" " -f1 | sort >attrchunks &&
	! grep -F -f attrchunks attrkeep
'

test_expect_success 'a multi-chunk .benchattributes without its chunks is refused' '
	new_server srv true &&
	push_objects srv refs/heads/main $cattr attrkeep &&
	! ref_is srv refs/heads/main $cattr &&
	test_grep "gitattributesChunksMissing" err
'

test_expect_success 'a multi-chunk .benchattributes with its chunks is checked and accepted' '
	new_server srv true &&
	cat attrkeep attrchunks >keep &&
	push_objects srv refs/heads/main $cattr keep &&
	ref_is srv refs/heads/main $cattr
'

test_expect_success 'an unsafe multi-chunk .benchattributes with its chunks is refused' '
	test_when_finished "bench -C src reset -q --hard $cattr" &&
	new_server srv true &&
	(
		cd src &&
		printf "%3000s text\n" x | tr " " a >>.benchattributes &&
		bench add .benchattributes &&
		bench commit -q -m long-line
	) &&
	cbad=$(bench -C src rev-parse HEAD) &&
	bench -C src rev-list --objects --exclude-external-chunks $cbad |
		cut -d" " -f1 >keep &&
	bench -C src cat-file manifest $cbad:.benchattributes | sed 1,4d |
		cut -d" " -f1 >>keep &&
	push_objects srv refs/heads/main $cbad keep &&
	! ref_is srv refs/heads/main $cbad &&
	test_grep "gitattributesLineLength" err
'

# A .benchmodules of several chunks, valid, then with an unsafe name.
make_modules () {
	for i in $(test_seq 12000)
	do
		printf "[submodule \"m%05d\"]\n\tpath = m%05d\n\turl = https://example.com/m%05d\n" $i $i $i ||
		return 1
	done
}

test_expect_success 'a multi-chunk .benchmodules with its chunks: valid accepted, unsafe refused' '
	test_when_finished "bench -C src reset -q --hard $cattr" &&
	(
		cd src &&
		make_modules >.benchmodules &&
		bench add .benchmodules &&
		bench commit -q -m modules &&
		test "$(bench cat-file manifest HEAD:.benchmodules | sed -n 4p)" -gt 1
	) &&
	cmod=$(bench -C src rev-parse HEAD) &&
	new_server srv true &&
	bench -C src rev-list --objects --exclude-external-chunks $cmod | cut -d" " -f1 >keep &&
	bench -C src cat-file manifest $cmod:.benchmodules | sed 1,4d | cut -d" " -f1 >>keep &&
	cat attrchunks >>keep &&
	push_objects srv refs/heads/main $cmod keep &&
	ref_is srv refs/heads/main $cmod &&
	bench -C srv fsck >out 2>&1 &&
	test_grep ! "dangling" out &&
	(
		cd src &&
		printf "[submodule \"../../hooks\"]\n\tpath = hooks\n\turl = https://example.com/h\n" >>.benchmodules &&
		bench add .benchmodules &&
		bench commit -q -m unsafe
	) &&
	cunsafe=$(bench -C src rev-parse HEAD) &&
	bench -C src rev-list --objects --exclude-external-chunks $cunsafe --not $cmod | cut -d" " -f1 >keep &&
	bench -C src cat-file manifest $cunsafe:.benchmodules | sed 1,4d | cut -d" " -f1 >>keep &&
	push_objects srv refs/heads/main $cunsafe keep &&
	! ref_is srv refs/heads/main $cunsafe &&
	test_grep "benchmodulesName" err
'

test_expect_success 'a stored multi-chunk manifest named .benchmodules in a new tree is refused' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	tree=$(printf "110644 manifest %s\t.benchmodules\n" \
		$(bench -C src rev-parse $c1:big) | bench -C src mktree) &&
	commit=$(bench -C src commit-tree -p $c1 -m modules $tree) &&
	printf "%s\n" $commit $tree >keep &&
	push_objects srv refs/heads/main $commit keep &&
	! ref_is srv refs/heads/main $commit &&
	test_grep "benchmodulesChunksMissing" err
'

test_expect_success 'without the setting a multi-chunk .benchattributes passes fsck as before' '
	new_repo plain &&
	(
		cd plain &&
		make_attributes plain >.benchattributes &&
		bench add .benchattributes &&
		bench commit -q -m attributes &&
		test "$(bench cat-file manifest HEAD:.benchattributes | sed -n 4p)" -gt 1 &&
		bench fsck --strict 2>err &&
		test_grep ! "ChunksMissing" err
	)
'

test_expect_success 'index-pack --strict works outside a repository' '
	cut -d" " -f1 objs1 | bench -C src pack-objects --stdout >full.pack &&
	nongit bench index-pack --strict --object-format=$(bench -C src rev-parse --show-object-format) \
		"$(pwd)/full.pack"
'

test_expect_success 'receive.maxBlobSize refuses a larger blob' '
	new_server srv true &&
	bench -C srv config receive.maxBlobSize 1000 &&
	cut -d" " -f1 objs1 >all1 &&
	push_objects srv refs/heads/main $c1 all1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "larger than the limit" err &&
	bench -C srv config receive.maxBlobSize 300k &&
	push_objects srv refs/heads/main $c1 all1 &&
	ref_is srv refs/heads/main $c1
'

test_expect_success 'receive.maxBlobSize takes a blob of exactly the limit' '
	new_server srv true &&
	cut -d" " -f1 objs1 >all1 &&
	largest=$(bench -C src cat-file --batch-check="%(objecttype) %(objectsize)" <all1 |
		sed -n "s/^blob //p" | sort -n | tail -n 1) &&
	bench -C srv config receive.maxBlobSize $((largest - 1)) &&
	push_objects srv refs/heads/main $c1 all1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "larger than the limit" err &&
	bench -C srv config receive.maxBlobSize $largest &&
	push_objects srv refs/heads/main $c1 all1 &&
	ref_is srv refs/heads/main $c1
'

test_expect_success 'receive.maxTreeSize and maxManifestSize refuse larger ones' '
	new_server srv true &&
	bench -C srv config receive.maxTreeSize 10 &&
	push_objects srv refs/heads/main $c1 keep1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "tree of .* larger than the limit" err &&
	new_server srv true &&
	bench -C srv config receive.maxManifestSize 100 &&
	push_objects srv refs/heads/main $c1 keep1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "manifest of .* larger than the limit" err
'

test_expect_success 'receive.maxInflatedSize refuses a pack inflating to more' '
	new_server srv true &&
	bench -C srv config receive.maxInflatedSize 100000 &&
	cut -d" " -f1 objs1 >all1 &&
	push_objects srv refs/heads/main $c1 all1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "inflates to more than" err
'

test_expect_success 'receive.maxCommitSize refuses a larger commit' '
	new_server srv true &&
	bench -C srv config receive.maxCommitSize 100 &&
	push_objects srv refs/heads/main $c1 keep1 &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "commit of .* larger than the limit" err
'

# A delta declaring a result larger than its type's limit is refused before
# the result is built: a tree of a few entries is pushed, then a thin pack
# whose new, larger tree is a delta against it.
test_expect_success 'a size limit is checked on a delta result' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	tree1=$(bench -C src rev-parse $c1^{tree}) &&
	small=$(bench -C src rev-parse $c1:small) &&
	{
		bench -C src ls-tree $c1 &&
		for i in $(test_seq 200)
		do
			printf "110644 manifest %s\tf%03d\n" $small $i || return 1
		done
	} | bench -C src mktree >tree2 &&
	commit=$(bench -C src commit-tree -p $c1 -m wide $(cat tree2)) &&
	bench -C srv config receive.maxTreeSize 1000 &&
	test $(bench -C src cat-file -s $tree1) -lt 1000 &&
	test $(bench -C src cat-file -s $(cat tree2)) -gt 1000 &&
	printf "REF_DELTA %s %s\nREF_DELTA %s %s\n" $(cat tree2) $tree1 $commit $c1 |
		(cd src && test-tool pack-deltas --num-objects 2) >delta.pack &&
	fmt=$(bench -C src rev-parse --show-object-format) &&
	echo "$c1 $commit refs/heads/mainQreport-status object-format=$fmt" >push.in &&
	echo 0000 >>push.in &&
	test-tool pkt-line pack <push.in | q_to_nul >push.pkt &&
	cat push.pkt delta.pack >push.stream &&
	{ bench receive-pack srv <push.stream >out 2>err || :; } &&
	! ref_is srv refs/heads/main $commit &&
	test_grep "tree of .* larger than the limit" err &&
	bench -C srv config --unset receive.maxTreeSize &&
	{ bench receive-pack srv <push.stream >out 2>err || :; } &&
	ref_is srv refs/heads/main $commit
'

# A thin pack whose base is absent on the server (the parts tree, never
# pushed) cannot be completed: refused, nothing fetched.
test_expect_success 'a thin pack whose base is absent is refused' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	printf "REF_DELTA %s %s\nREF_DELTA %s %s\n" $(cat tree2) $(bench -C src rev-parse $cpart^{tree}) $commit $c1 |
		(cd src && test-tool pack-deltas --num-objects 2) >thin.pack &&
	fmt=$(bench -C src rev-parse --show-object-format) &&
	echo "$c1 $commit refs/heads/mainQreport-status object-format=$fmt" >push.in &&
	echo 0000 >>push.in &&
	test-tool pkt-line pack <push.in | q_to_nul >push.pkt &&
	cat push.pkt thin.pack >push.stream &&
	{ bench receive-pack srv <push.stream >out 2>err || :; } &&
	! ref_is srv refs/heads/main $commit &&
	test_grep "unresolved delta" err
'

# Push to server $1 the update of refs/heads/main from $2 to $3, with the
# pack in file $4 (made by test-tool pack-deltas).
push_pack () {
	fmt=$(bench -C src rev-parse --show-object-format) &&
	echo "$2 $3 refs/heads/mainQreport-status object-format=$fmt" >push.in &&
	echo 0000 >>push.in &&
	test-tool pkt-line pack <push.in | q_to_nul >push.pkt &&
	cat push.pkt "$4" >push.stream &&
	{ bench receive-pack "$1" <push.stream >out 2>err || :; }
}

test_expect_success 'setup: a small tree to send as a delta of the wide one' '
	{
		bench -C src ls-tree $c1 &&
		printf "110644 manifest %s\tf001\n" $small
	} | bench -C src mktree >tree3 &&
	test $(bench -C src cat-file -s $(cat tree3)) -lt 1000 &&
	c3=$(bench -C src commit-tree -p $c1 -m narrow $(cat tree3))
'

test_expect_success 'receive.maxDeltaSize refuses a delta whose result is larger' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	test $(bench -C src cat-file -s $(cat tree2)) -gt 5000 &&
	bench -C srv config receive.maxDeltaSize 5000 &&
	printf "REF_DELTA %s %s\nREF_DELTA %s %s\n" $(cat tree2) $tree1 $commit $c1 |
		(cd src && test-tool pack-deltas --num-objects 2) >delta.pack &&
	push_pack srv $c1 $commit delta.pack &&
	! ref_is srv refs/heads/main $commit &&
	test_grep "delta result of .* larger than the limit" err &&
	bench -C srv config --unset receive.maxDeltaSize &&
	push_pack srv $c1 $commit delta.pack &&
	ref_is srv refs/heads/main $commit
'

test_expect_success 'receive.maxDeltaSize takes a delta result of exactly the limit' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	size=$(bench -C src cat-file -s $(cat tree2)) &&
	test $(bench -C src cat-file -s $tree1) -lt $size &&
	printf "REF_DELTA %s %s\nREF_DELTA %s %s\n" $(cat tree2) $tree1 $commit $c1 |
		(cd src && test-tool pack-deltas --num-objects 2) >delta.pack &&
	bench -C srv config receive.maxDeltaSize $((size - 1)) &&
	push_pack srv $c1 $commit delta.pack &&
	! ref_is srv refs/heads/main $commit &&
	test_grep "delta result of .* larger than the limit" err &&
	bench -C srv config receive.maxDeltaSize $size &&
	push_pack srv $c1 $commit delta.pack &&
	ref_is srv refs/heads/main $commit
'

test_expect_success 'receive.maxDeltaSize refuses a delta whose base is larger (in the pack)' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	bench -C srv config receive.maxDeltaSize 1000 &&
	printf "FULL %s\nREF_DELTA %s %s\nFULL %s\n" $(cat tree2) $(cat tree3) $(cat tree2) $c3 |
		(cd src && test-tool pack-deltas --num-objects 3) >base.pack &&
	push_pack srv $c1 $c3 base.pack &&
	! ref_is srv refs/heads/main $c3 &&
	test_grep "delta base of .* larger than the limit" err &&
	bench -C srv config --unset receive.maxDeltaSize &&
	push_pack srv $c1 $c3 base.pack &&
	ref_is srv refs/heads/main $c3
'

test_expect_success 'receive.maxDeltaSize refuses a delta whose base is larger (thin)' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	push_pack srv $c1 $commit delta.pack &&
	ref_is srv refs/heads/main $commit &&
	bench -C srv config receive.maxDeltaSize 1000 &&
	printf "REF_DELTA %s %s\nFULL %s\n" $(cat tree3) $(cat tree2) $c3 |
		(cd src && test-tool pack-deltas --num-objects 2) >thin3.pack &&
	push_pack srv $commit $c3 thin3.pack &&
	! ref_is srv refs/heads/main $c3 &&
	test_grep "delta base (already stored) of .* larger than the limit" err &&
	bench -C srv config --unset receive.maxDeltaSize &&
	push_pack srv $commit $c3 thin3.pack &&
	ref_is srv refs/heads/main $c3
'

# The deltas in pack $1 (an .idx), as "<oid> <base>" lines.
pack_deltas () {
	bench -C src verify-pack -v "$PWD/$1" |
		awk "NF == 7 && \$2 != \"chain\" { print \$1, \$7 }"
}

test_expect_success 'pack-objects makes and reuses no delta over the limit' '
	{
		bench -C src ls-tree $(cat tree2) &&
		printf "110644 manifest %s\tg000\n" $small
	} | bench -C src mktree >tree4 &&
	printf "%s\n%s\n" $(cat tree2) $(cat tree4) >trees &&
	rm -rf packs && mkdir packs &&
	bench -C src pack-objects ../packs/all <trees >/dev/null &&
	pack_deltas packs/all-*.idx >deltas-all &&
	test_line_count = 1 deltas-all &&
	GIT_TEST_BENCH_DELTA_MAX_SIZE=1000 \
		bench -C src pack-objects ../packs/small <trees >/dev/null &&
	pack_deltas packs/small-*.idx >deltas-small &&
	test_must_be_empty deltas-small &&
	rm -rf reuse &&
	cp -r src reuse &&
	packdir="$(bench -C reuse rev-parse --absolute-git-dir)/objects/pack" &&
	for f in packs/all-*
	do
		cp "$f" "$packdir/pack-${f#packs/all-}" || return 1
	done &&
	bench -C reuse prune-packed &&
	bench -C reuse pack-objects ../packs/again <trees >/dev/null &&
	pack_deltas packs/again-*.idx >deltas-again &&
	test_line_count = 1 deltas-again &&
	GIT_TEST_BENCH_DELTA_MAX_SIZE=1000 \
		bench -C reuse pack-objects ../packs/reused <trees >/dev/null &&
	pack_deltas packs/reused-*.idx >deltas-reused &&
	test_must_be_empty deltas-reused
'

test_expect_success 'a re-sent object over the limit is compared by streaming' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 &&
	ref_is srv refs/heads/main $c1 &&
	bench -C srv config core.bigFileThreshold 100 &&
	(
		GIT_TEST_BENCH_DELTA_MAX_SIZE=100 &&
		export GIT_TEST_BENCH_DELTA_MAX_SIZE &&
		push_objects srv refs/heads/main $c1 keep1
	) &&
	test_grep "unpack ok" out &&
	ref_is srv refs/heads/main $c1
'

test_expect_success 'bench fsck walks the chunks of a multi-chunk .benchattributes' '
	new_server srv true &&
	cat attrkeep attrchunks >keep &&
	push_objects srv refs/heads/main $cattr keep &&
	ref_is srv refs/heads/main $cattr &&
	bench -C srv fsck >out 2>err &&
	test_grep ! "dangling" out &&
	new_server loose true &&
	bench -C loose config receive.unpackLimit 100000 &&
	push_objects loose refs/heads/main $cattr keep &&
	ref_is loose refs/heads/main $cattr &&
	chunk=$(head -n 1 attrchunks) &&
	rm "loose/objects/$(test_oid_to_path $chunk)" &&
	test_must_fail bench -C loose fsck >out 2>err &&
	test_grep "missing blob $chunk" out
'

# A shallow clone sends its cut-off commits as "shallow" lines. A push is
# refused only when its new history reaches a cut-off before the server's
# own history (the server would become shallow): a shallow clone of this
# server pushes, a shallow clone of another repository into it does not.
test_expect_success 'a push from a shallow clone: of this server taken, of another refused' '
	new_server srv true &&
	new_repo hist &&
	for i in 1 2 3
	do
		echo $i >hist/f &&
		bench -C hist add f &&
		bench -C hist commit -q -m $i || return 1
	done &&
	bench -C hist push -q ../srv HEAD:refs/heads/main &&
	bench clone -q --depth 1 --branch main "file://$(pwd)/srv" sh1 &&
	test_line_count = 1 sh1/.bench/shallow &&
	echo 4 >sh1/f &&
	bench -C sh1 commit -q -a -m 4 &&
	bench -C sh1 push -q origin HEAD:refs/heads/main &&
	test $(bench -C srv rev-list --count main) = 4 &&
	test_path_is_missing srv/shallow &&

	new_server srv2 true &&
	bench clone -q --depth 1 "file://$(pwd)/hist" sh2 &&
	test_must_fail bench -C sh2 push ../srv2 HEAD:refs/heads/main 2>err &&
	test_grep "shallow update not allowed" err &&
	test_must_fail bench -C srv2 rev-parse --verify -q main &&
	test_path_is_missing srv2/shallow
'

test_expect_success 'receive.maxCommands refuses more command lines' '
	new_server srv true &&
	bench -C srv config receive.maxCommands 1 &&
	push_objects srv refs/heads/main $c1 keep1 \
		"$(test_oid zero) $c1 refs/heads/other" &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "more than 1 commands" err &&
	bench -C srv config receive.maxCommands 2 &&
	push_objects srv refs/heads/main $c1 keep1 \
		"$(test_oid zero) $c1 refs/heads/other" &&
	ref_is srv refs/heads/other $c1 &&
	long=refs/heads/$(printf "%9000s" x | tr " " y) &&
	push_objects srv refs/heads/third $c1 keep1 \
		"$(test_oid zero) $c1 $long" &&
	! ref_is srv refs/heads/third $c1 &&
	test_grep "command line longer than" err &&
	bench -C srv config receive.maxCommands 2 &&
	push_objects srv refs/heads/fourth $c1 keep1 "shallow $c1" \
		"shallow $(bench -C src rev-parse $c1^{tree})" &&
	! ref_is srv refs/heads/fourth $c1 &&
	test_grep "more than 2 commands" err
'

test_expect_success 'a push certificate that was not offered is refused' '
	new_server srv true &&
	push_objects srv refs/heads/main $c1 keep1 push-cert \
		"certificate version 0.1" push-cert-end &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "push certificate not advertised" err
'

test_expect_success 'receive.maxCommands counts the lines of a push certificate' '
	new_server srv true &&
	bench -C srv config receive.certNonceSeed seed &&
	bench -C srv config receive.maxCommands 4 &&
	push_objects srv refs/heads/main $c1 keep1 push-cert \
		"certificate version 0.1" "pusher a" "pushee b" "nonce c" \
		push-cert-end &&
	! ref_is srv refs/heads/main $c1 &&
	test_grep "more than 4 commands" err
'

test_expect_success 'fsck refuses a tree naming .bench in any spelling' '
	new_server srv true &&
	empty=$(bench -C src mktree </dev/null) &&
	for name in .bench .BENCH BENCH~1 .bench. ".bench " "$(printf ".ben\342\200\214ch")"
	do
		tree=$(printf "040000 tree %s\t%s\n" $empty "$name" | bench -C src mktree) &&
		commit=$(bench -C src commit-tree -m dot $tree) &&
		printf "%s\n" $commit $tree $empty >keep &&
		push_objects srv refs/heads/dot $commit keep &&
		! ref_is srv refs/heads/dot $commit &&
		test_grep "hasDotgit" err || return 1
	done
'

for mode in bench compat
do
	test_expect_success "checkout refuses .bench spellings ($mode mode)" '
		rm -rf co &&
		if test $mode = compat
		then
			bench init -q --git-compat co
		else
			bench init -q co
		fi &&
		(
			cd co &&
			blob=$(echo x | bench hash-object -w --stdin) &&
			bench config core.protectNTFS true &&
			bench config core.protectHFS true &&
			bench update-index --add --cacheinfo 100644,$blob,benchy/x &&
			for name in BENCH~1 .bench. "$(printf ".ben\342\200\214ch")"
			do
				test_must_fail bench update-index --add \
					--cacheinfo 100644,$blob,"$name/x" 2>err &&
				test_grep "cannot add" err || return 1
			done
		)
	'
done

# Compatibility mode: bench.externalChunks and the receive limits change
# nothing (the server here is a plain repository, no bench extensions).
test_expect_success 'compatibility mode: the setting and the limits are not read' '
	bench init -q --git-compat plainsrc &&
	(
		cd plainsrc &&
		echo data >file &&
		bench add file &&
		bench commit -q -m plain
	) &&
	cp=$(bench -C plainsrc rev-parse HEAD) &&
	bench -C plainsrc rev-list --objects $cp | cut -d" " -f1 >plainobjs &&
	for setting in no yes
	do
		rm -rf "psrv-$setting" &&
		bench init -q --git-compat --bare "psrv-$setting" &&
		bench -C "psrv-$setting" config receive.fsckObjects true &&
		bench -C "psrv-$setting" config receive.unpackLimit 1 &&
		if test $setting = yes
		then
			bench -C psrv-yes config bench.externalChunks true &&
			bench -C psrv-yes config receive.maxBlobSize 1 &&
			bench -C psrv-yes config receive.maxDeltaSize 1 &&
			bench -C psrv-yes config receive.maxCommands nonsense &&
			printf "[receive]\n\tmaxTreeSize\n" >>psrv-yes/config
		fi &&
		fmt=$(bench -C plainsrc rev-parse --show-object-format) &&
		echo "$(test_oid zero) $cp refs/heads/mainQreport-status object-format=$fmt" >push.in &&
		echo 0000 >>push.in &&
		test-tool pkt-line pack <push.in | q_to_nul >push.pkt &&
		bench -C plainsrc pack-objects --stdout <plainobjs >push.pack &&
		cat push.pkt push.pack >push.stream &&
		{ bench receive-pack "psrv-$setting" <push.stream >"out-$setting" 2>"err-$setting" || :; } &&
		ref_is "psrv-$setting" refs/heads/main $cp || return 1
	done &&
	test_cmp out-no out-yes &&
	test_cmp err-no err-yes &&
	bench -C psrv-yes rev-list --objects --all >list-yes &&
	bench -C psrv-no rev-list --objects --all >list-no &&
	test_cmp list-no list-yes
'

test_expect_success 'compatibility mode: pack-objects ignores the delta limit' '
	(
		cd plainsrc &&
		test_seq 1000 >file &&
		bench add file &&
		bench commit -q -m long &&
		test_seq 1001 >file &&
		bench add file &&
		bench commit -q -m longer
	) &&
	bench -C plainsrc rev-list --objects --all | cut -d" " -f1 >plainall &&
	bench -C plainsrc pack-objects --threads=1 --stdout <plainall >plain-no.pack &&
	GIT_TEST_BENCH_DELTA_MAX_SIZE=100 \
		bench -C plainsrc pack-objects --threads=1 --stdout <plainall >plain-yes.pack &&
	test_cmp plain-no.pack plain-yes.pack
'

test_expect_success 'compatibility mode: fsck refuses .bench spellings on push' '
	rm -rf psrv &&
	bench init -q --git-compat --bare psrv &&
	bench -C psrv config receive.fsckObjects true &&
	bench -C psrv config receive.unpackLimit 1 &&
	empty=$(bench -C plainsrc mktree </dev/null) &&
	for name in .bench BENCH~1 "$(printf ".ben\342\200\214ch")"
	do
		tree=$(printf "040000 tree %s\t%s\n" $empty "$name" | bench -C plainsrc mktree) &&
		commit=$(bench -C plainsrc commit-tree -m dot $tree) &&
		fmt=$(bench -C plainsrc rev-parse --show-object-format) &&
		echo "$(test_oid zero) $commit refs/heads/dotQreport-status object-format=$fmt" >push.in &&
		echo 0000 >>push.in &&
		test-tool pkt-line pack <push.in | q_to_nul >push.pkt &&
		printf "%s\n" $commit $tree $empty |
			bench -C plainsrc pack-objects --stdout >push.pack &&
		cat push.pkt push.pack >push.stream &&
		{ bench receive-pack psrv <push.stream >out 2>err || :; } &&
		! ref_is psrv refs/heads/dot $commit &&
		test_grep "hasDotgit" err || return 1
	done
'

test_done
