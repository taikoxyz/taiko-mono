import EtnaProofs.PerBlockCommittee

namespace Etna.Design.Encoding

private theorem ofDigitsBE_append (base : Nat) (digits : List Nat) (digit : Nat) :
    ofDigitsBE base (digits ++ [digit]) = ofDigitsBE base digits * base + digit := by
  simp [ofDigitsBE, List.foldl_append]

private theorem digitsBE_length (base width n : Nat) : (digitsBE base width n).length = width := by
  induction width generalizing n with
  | zero => rfl
  | succ width ih => simp [digitsBE, ih]

private theorem digitsBE_lt {base : Nat} (positive : 0 < base) :
    ∀ {width n digit : Nat}, digit ∈ digitsBE base width n → digit < base
  | 0, _, _, member => by simp [digitsBE] at member
  | width + 1, n, digit, member => by
    simp only [digitsBE, List.mem_append, List.mem_singleton] at member
    rcases member with member | rfl
    · exact digitsBE_lt positive member
    · exact Nat.mod_lt n positive

private theorem ofDigitsBE_digitsBE (base width n : Nat) :
    ofDigitsBE base (digitsBE base width n) = n % base ^ width := by
  induction width generalizing n with
  | zero => simp [digitsBE, ofDigitsBE, Nat.mod_one]
  | succ width ih =>
    rw [digitsBE, ofDigitsBE_append, ih, Nat.pow_succ, Nat.mul_comm (base ^ width), Nat.mod_mul,
      Nat.mul_comm base, Nat.add_comm]

private theorem digitsBE_ofDigitsBE {base : Nat} (positive : 0 < base) :
    ∀ (width : Nat) (digits : List Nat), digits.length = width → (∀ d ∈ digits, d < base) →
      digitsBE base width (ofDigitsBE base digits) = digits
  | 0, digits, length, _ => (List.eq_nil_of_length_eq_zero length).symm ▸ rfl
  | width + 1, digits, length, small => by
    have nonempty : digits ≠ [] := by
      intro empty
      simp [empty] at length
    rw [← List.dropLast_concat_getLast nonempty] at length small ⊢
    have last := small _ (List.mem_append_right _ (List.mem_singleton_self _))
    have initLength : digits.dropLast.length = width := by simpa using length
    rw [digitsBE, ofDigitsBE_append, Nat.add_comm, Nat.add_mul_div_right _ _ positive,
      Nat.div_eq_of_lt last, Nat.zero_add, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt last,
      digitsBE_ofDigitsBE positive width _ initLength
        (fun d member ↦ small d (List.mem_append_left _ member))]

private theorem bytesBE_length (width n : Nat) : (bytesBE width n).length = width := by
  simp [bytesBE, digitsBE_length]

private theorem toNat_bytesBE (width n : Nat) :
    (bytesBE width n).map UInt8.toNat = digitsBE 256 width n := by
  rw [bytesBE, List.map_map]
  conv => rhs; rw [← List.map_id (digitsBE 256 width n)]
  apply List.map_congr_left
  intro digit member
  simp only [Function.comp_apply, UInt8.toNat_ofNat', id]
  exact Nat.mod_eq_of_lt (digitsBE_lt (by decide) member)

/-- ENC-A-10, ENC-A-36a: reading `uintN_be(n)` back gives n mod 2^N, so a value that fits its
field is recovered exactly. -/
theorem readBE_bytesBE (width n : Nat) : readBE (bytesBE width n) = n % 256 ^ width := by
  rw [readBE, toNat_bytesBE, ofDigitsBE_digitsBE]

/-- ENC-A-10: every byte string is the big-endian encoding of its value at its own width, so a
fixed-width field has exactly one encoding. -/
theorem bytesBE_readBE (bytes : List UInt8) : bytesBE bytes.length (readBE bytes) = bytes := by
  have small : ∀ d ∈ bytes.map UInt8.toNat, d < 256 := by
    intro d member
    obtain ⟨byte, _, rfl⟩ := List.mem_map.mp member
    exact byte.toNat_lt
  have digits := digitsBE_ofDigitsBE (by decide) bytes.length (bytes.map UInt8.toNat)
    (List.length_map ..) small
  rw [bytesBE, readBE, digits, List.map_map]
  conv => rhs; rw [← List.map_id bytes]
  apply List.map_congr_left
  intro byte _
  simp

private theorem bytesBE_succ (width n : Nat) :
    bytesBE (width + 1) n = bytesBE width (n / 256) ++ [UInt8.ofNat (n % 256)] := by
  simp [bytesBE, digitsBE]

private theorem bytesBE_getElem? : ∀ {width j : Nat} (n : Nat), j < width →
    (bytesBE width n)[width - 1 - j]? = some (UInt8.ofNat (n / 256 ^ j % 256))
  | 0, _, _, small => absurd small (Nat.not_lt_zero _)
  | width + 1, 0, n, _ => by
    rw [bytesBE_succ, List.getElem?_append_right (by simp [bytesBE_length])]
    simp [bytesBE_length]
  | width + 1, j + 1, n, small => by
    rw [bytesBE_succ, List.getElem?_append_left (by simp [bytesBE_length]; omega),
      show width + 1 - 1 - (j + 1) = width - 1 - j by omega,
      bytesBE_getElem? (n / 256) (by omega), Nat.div_div_eq_div_mul, Nat.pow_succ,
      Nat.mul_comm (256 ^ j)]

private theorem readBE_lt (bytes : List UInt8) : readBE bytes < 256 ^ bytes.length := by
  have same := readBE_bytesBE bytes.length (readBE bytes)
  rw [bytesBE_readBE] at same
  rw [same]
  exact Nat.mod_lt _ (Nat.pow_pos (by decide))

private theorem tagWord_length (tag : String) : (tagWord tag).length = 32 := by
  simp only [tagWord, List.length_take, List.length_append, List.length_replicate]
  omega

private theorem word_length (n : Nat) : (word n).length = 32 := bytesBE_length 32 n

private theorem word_limit : (256 : Nat) ^ 32 = limit256 := by
  rw [limit256, show (256 : Nat) = 2 ^ 8 from rfl, ← Nat.pow_mul]

/-- The uint256 call argument and the event's sole data word carry the same value. -/
theorem min_stake_encoding {value : Nat} (fits : value < limit256) :
    (setMinStakeCalldata value).length = 36 ∧
    (setMinStakeCalldata value).take 4 = [0x8c, 0x80, 0xfd, 0x90] ∧
    (setMinStakeCalldata value).drop 4 = (minStakeUpdatedLog value).2 ∧
    (minStakeUpdatedLog value).1 =
      [0x47ab46f2c8d4258304a2f5551c1cbdb6981be49631365d1ba7191288a73f39ef] ∧
    readBE (minStakeUpdatedLog value).2 = value := by
  have decoded : readBE (word value) = value := by
    rw [word, readBE_bytesBE, word_limit, Nat.mod_eq_of_lt fits]
  have size := word_length value
  unfold setMinStakeCalldata minStakeUpdatedLog
  generalize word value = data at size decoded ⊢
  exact ⟨by simp [size], rfl, rfl, rfl, decoded⟩

/-- The indexed address and the event data identify both arguments of setKeyAllowed. -/
theorem key_allowed_encoding {ckAddr : Nat} (fits : ckAddr < 2^160) (allowed : Bool) :
    (setKeyAllowedCalldata ckAddr allowed).length = 68 ∧
    (setKeyAllowedCalldata ckAddr allowed).take 4 = [0xb4, 0xdf, 0xd8, 0x3b] ∧
    readBE (((setKeyAllowedCalldata ckAddr allowed).drop 4).take 32) = ckAddr ∧
    (keyAllowedSetLog ckAddr allowed).1 =
      [0xb00349a2d43d6498408e3264e01b929cab36195bcb35f0eb29944ba148e2e671, ckAddr] ∧
    (setKeyAllowedCalldata ckAddr allowed).drop 36 = (keyAllowedSetLog ckAddr allowed).2 ∧
    readBE (keyAllowedSetLog ckAddr allowed).2 = allowed.toNat := by
  have address : readBE (word ckAddr) = ckAddr := by
    rw [word, readBE_bytesBE, word_limit, Nat.mod_eq_of_lt (show ckAddr < limit256 by
      unfold limit256
      omega)]
  have flag : readBE (word allowed.toNat) = allowed.toNat := by
    rw [word, readBE_bytesBE, word_limit, Nat.mod_eq_of_lt (by cases allowed <;> decide)]
  have size := word_length ckAddr
  have dataSize := word_length allowed.toNat
  unfold setKeyAllowedCalldata keyAllowedSetLog
  generalize word ckAddr = addr at size address ⊢
  generalize word allowed.toNat = data at dataSize flag ⊢
  simp [size, dataSize, address, flag, List.take_append, List.drop_append]

private theorem word_inj {a b : Nat} (same : word a = word b) : a % limit256 = b % limit256 := by
  have values := congrArg readBE same
  rwa [word, word, readBE_bytesBE, readBE_bytesBE, word_limit] at values

private theorem word_fits_injective {a b : Nat} (aFits : a < limit256) (bFits : b < limit256)
    (same : word a = word b) : a = b := by
  simpa only [Nat.mod_eq_of_lt aFits, Nat.mod_eq_of_lt bFits] using word_inj same

private theorem map_sum_bound {α : Type} (items : List α) (size : α → Nat) (bound : Nat)
    (fits : ∀ item ∈ items, size item ≤ bound) :
    (items.map size).sum ≤ items.length * bound := by
  induction items with
  | nil => simp
  | cons head tail ih =>
    have first := fits head List.mem_cons_self
    have rest := ih fun x hx ↦ fits x (List.mem_cons_of_mem _ hx)
    simp only [List.map_cons, List.sum_cons, List.length_cons, Nat.succ_mul]
    omega

/-- The seven bounded proof paths and the L1 header fit the anchor limit even with RLP
overhead. Raw path authentication and RLP decoding are adapter obligations. -/
theorem bounded_anchor_fits {header bytes : Nat} {paths : List (List Nat)}
    (raw : header ≤ 4096) (count : paths.length = 7)
    (nodes : ∀ path ∈ paths, path.length ≤ 65 ∧ ∀ n ∈ path, n ≤ 532)
    (layout : bytes ≤ anchorItemBound header paths) :
    bytes < 250000 ∧ anchorItemFits bytes = true := by
  have proofs := map_sum_bound paths (fun path ↦ 9 + (path.map (· + 3)).sum)
      (9 + 65 * 535) (by
        intro path member
        obtain ⟨length, widths⟩ := nodes path member
        have := map_sum_bound path (· + 3) 535 (fun n hn ↦ Nat.add_le_add_right (widths n hn) 3)
        omega)
  dsimp only [anchorItemBound] at layout
  simp only [anchorItemFits, decide_eq_true_eq]
  rw [count] at proofs
  omega

/-- A list of bytes32 cuts is recovered uniquely from its Solidity packed encoding. -/
theorem packedCutLeaves_injective {left right : List Hash}
    (leftFits : ∀ leaf ∈ left, leaf < limit256) (rightFits : ∀ leaf ∈ right, leaf < limit256)
    (same : packedCutLeaves left = packedCutLeaves right) : left = right := by
  induction left generalizing right with
  | nil =>
    cases right with
    | nil => rfl
    | cons h t =>
      have length := congrArg List.length same
      simp [packedCutLeaves, word_length] at length <;> omega
  | cons head tail ih =>
    cases right with
    | nil =>
      have length := congrArg List.length same
      simp [packedCutLeaves, word_length] at length <;> omega
    | cons other rest =>
      change word head ++ packedCutLeaves tail = word other ++ packedCutLeaves rest at same
      obtain ⟨heads, tails⟩ := List.append_inj same (by simp [word_length])
      rw [word_fits_injective (leftFits _ (by simp)) (rightFits _ (by simp)) heads,
        ih (fun leaf member ↦ leftFits leaf (by simp [member]))
          (fun leaf member ↦ rightFits leaf (by simp [member])) tails]

/-- At a given height the three ABI words bind both checkpoint hashes. -/
theorem cutLeafPreimage_fields {height el comet el' comet' : Nat}
    (elFits : el < limit256) (cometFits : comet < limit256)
    (elFits' : el' < limit256) (cometFits' : comet' < limit256)
    (same : cutLeafPreimage height el comet = cutLeafPreimage height el' comet') :
    el' = el ∧ comet' = comet := by
  simp only [cutLeafPreimage, List.append_assoc, List.append_right_inj] at same
  obtain ⟨elEq, cometEq⟩ := List.append_inj same (by simp [word_length])
  exact ⟨word_fits_injective elFits' elFits elEq.symm,
    word_fits_injective cometFits' cometFits cometEq.symm⟩

private theorem ascii_toNat {n : Nat} (ascii : n < 128) : (Char.ofNat n).toNat = n := by
  unfold Char.ofNat
  rw [dite_eq_left_of_eq_true (eq_true (Or.inl (by omega)))]
  rfl

private theorem base64UrlCode_lt (digit : Nat) : base64UrlCode digit < 128 := by
  unfold base64UrlCode
  repeat' split
  all_goals omega

private theorem base64UrlCode_injective {a b : Nat} (smallA : a < 64) (smallB : b < 64)
    (same : base64UrlCode a = base64UrlCode b) : a = b := by
  unfold base64UrlCode at same
  repeat' split at same
  all_goals omega

private theorem base64Url_injective : ∀ {as bs : List Nat}, (∀ d ∈ as, d < 64) →
    (∀ d ∈ bs, d < 64) →
    as.map (fun d ↦ Char.ofNat (base64UrlCode d)) = bs.map (fun d ↦ Char.ofNat (base64UrlCode d)) →
    as = bs
  | [], [], _, _, _ => rfl
  | [], _ :: _, _, _, same => by simp at same
  | _ :: _, [], _, _, same => by simp at same
  | a :: as, b :: bs, smallA, smallB, same => by
    simp only [List.map_cons, List.cons.injEq] at same
    have codes := congrArg Char.toNat same.1
    rw [ascii_toNat (base64UrlCode_lt a), ascii_toNat (base64UrlCode_lt b)] at codes
    rw [base64UrlCode_injective (smallA a (by simp)) (smallB b (by simp)) codes,
      base64Url_injective (fun d member ↦ smallA d (by simp [member]))
        (fun d member ↦ smallB d (by simp [member])) same.2]

private theorem sixtyFour_pow : (64 : Nat) ^ 43 = 4 * limit256 := by
  rw [limit256, show (64 : Nat) = 2 ^ 6 from rfl, ← Nat.pow_mul,
    show (4 : Nat) = 2 ^ 2 from rfl, ← Nat.pow_add, show 6 * 43 = 2 + 256 from rfl]

/-- ENC-A-7, CONS-3.1-4: a chain_id is exactly 48 ASCII characters. The vectors compare six samples
with the client's RFC 4648 encoder. -/
theorem cometChainId_ascii (chainDomain : Hash) :
    (cometChainId chainDomain).length = 48 ∧
      ∀ c ∈ (cometChainId chainDomain).toList, c.toNat < 128 := by
  refine ⟨by rw [cometChainId, String.length_ofList, List.length_append, List.length_map,
    digitsBE_length]; rfl, ?_⟩
  intro c member
  simp only [cometChainId, String.toList_ofList, List.mem_append, List.mem_map] at member
  rcases member with literal | ⟨digit, _, rfl⟩
  · simp only [List.mem_cons, List.mem_nil_iff, or_false] at literal
    rcases literal with rfl | rfl | rfl | rfl | rfl <;> decide
  · rw [ascii_toNat (base64UrlCode_lt digit)]
    exact base64UrlCode_lt digit

/-- ENC-A-7, ENC-A-8, CONS-3.1-4: the chain_id keeps the whole 256-bit chainDomain, without
truncation: two digests with one chain_id agree in all 256 bits. -/
theorem cometChainId_injective {a b : Hash} (same : cometChainId a = cometChainId b) :
    a % limit256 = b % limit256 := by
  have chars := List.append_cancel_left (String.ofList_injective same)
  have digits := base64Url_injective (fun _ member ↦ digitsBE_lt (by decide) member)
    (fun _ member ↦ digitsBE_lt (by decide) member) chars
  have values := congrArg (ofDigitsBE 64) digits
  have positive : 0 < limit256 := Nat.two_pow_pos 256
  rw [ofDigitsBE_digitsBE, ofDigitsBE_digitsBE, sixtyFour_pow,
    Nat.mod_eq_of_lt (Nat.mul_lt_mul_of_pos_left (Nat.mod_lt a positive) (by decide)),
    Nat.mod_eq_of_lt (Nat.mul_lt_mul_of_pos_left (Nat.mod_lt b positive) (by decide))] at values
  exact Nat.eq_of_mul_eq_mul_left (by decide) values

/-- ENC-A-6, CONS-3.1-5: when keccak does not collide on two chainDomain preimages, equal chain_ids
come from equal L1 and L2 chain ids, Inbox proxy and generation, each below 2^256. `binds` speaks of
these two preimages only: no 256-bit hash is injective on every byte string. -/
theorem cometChainId_binds_domain {keccak : Keccak256}
    {l1 l2 inbox generation l1' l2' inbox' generation' : Nat}
    (fits : l1 < limit256 ∧ l2 < limit256 ∧ inbox < limit256 ∧ generation < limit256)
    (fits' : l1' < limit256 ∧ l2' < limit256 ∧ inbox' < limit256 ∧ generation' < limit256)
    (binds : KeccakBinds keccak (chainDomainPreimage l1 l2 inbox generation)
      (chainDomainPreimage l1' l2' inbox' generation'))
    (same : cometChainId (keccak (chainDomainPreimage l1 l2 inbox generation)) =
      cometChainId (keccak (chainDomainPreimage l1' l2' inbox' generation'))) :
    l1 = l1' ∧ l2 = l2' ∧ inbox = inbox' ∧ generation = generation' := by
  have digests := cometChainId_injective same
  rw [Nat.mod_eq_of_lt (Fin.isLt _), Nat.mod_eq_of_lt (Fin.isLt _)] at digests
  have preimages := binds (Fin.ext digests)
  unfold chainDomainPreimage at preimages
  have lengths : ∀ a b c : Nat,
      (tagWord "ETNA_COMET_DOMAIN_V1" ++ word a ++ word b ++ word c).length = 128 := by
    intro a b c
    simp only [List.length_append, tagWord_length, word_length]
  obtain ⟨front, last⟩ := List.append_inj preimages (by rw [lengths, lengths])
  obtain ⟨front, third⟩ := List.append_inj front (by simp only [List.length_append, tagWord_length, word_length])
  obtain ⟨front, second⟩ := List.append_inj front (by simp only [List.length_append, tagWord_length, word_length])
  have first := (List.append_inj front (by simp only [tagWord_length])).2
  have equal : ∀ {a b : Nat}, a < limit256 → b < limit256 → word a = word b → a = b :=
    fun fitsA fitsB words ↦ by
      have values := word_inj words
      rwa [Nat.mod_eq_of_lt fitsA, Nat.mod_eq_of_lt fitsB] at values
  exact ⟨equal fits.1 fits'.1 first, equal fits.2.1 fits'.2.1 second,
    equal fits.2.2.1 fits'.2.2.1 third, equal fits.2.2.2 fits'.2.2.2 last⟩

/-- CONS-3.1-5, CONS-3.4-5, ENC-A-6: when a chain_id adapter computes appendix A's chain_ids for
one deployment and keccak does not collide on the preimages of two generations below 2^48, the two
share a chain_id only if they are the same generation, so a matching chain_id pins the
generation. -/
theorem chainIds_separate_generations {chainId : Nat → String} {keccak : Keccak256}
    {l1 l2 inbox : Nat} (derived : ChainIdsFrom chainId keccak l1 l2 inbox)
    (deployment : l1 < limit256 ∧ l2 < limit256 ∧ inbox < limit256) {generation generation' : Nat}
    (fits : generation < limit48) (fits' : generation' < limit48)
    (binds : KeccakBinds keccak (chainDomainPreimage l1 l2 inbox generation)
      (chainDomainPreimage l1 l2 inbox generation'))
    (same : chainId generation = chainId generation') : generation = generation' := by
  have below : limit48 ≤ limit256 := Nat.pow_le_pow_right (by decide) (by decide)
  rw [derived, derived] at same
  exact (cometChainId_binds_domain
    ⟨deployment.1, deployment.2.1, deployment.2.2, Nat.lt_of_lt_of_le fits below⟩
    ⟨deployment.1, deployment.2.1, deployment.2.2, Nat.lt_of_lt_of_le fits' below⟩ binds same).2.2.2

end Etna.Design.Encoding

namespace Etna.Design.PerBlockCommittee

open Encoding

/-- ENC-A-10, CONS-3.2-5: the decoder accepts exactly the 29-byte encodings of in-range fields:
first byte 100, then uint48 generation, uint48 anchor number and uint128 missBitmap, big-endian.
Any other length or first byte is rejected, and no two byte strings decode to the same fields. -/
theorem decodeExtraData_iff {bytes : List UInt8} {x : ExtraData} :
    decodeExtraData bytes = some x ↔ x.fits = true ∧ encodeExtraData x = bytes := by
  have widths : ∀ g a m : Nat, (⟨g, a, m⟩ : ExtraData).fits = true ↔
      g < 256 ^ 6 ∧ a < 256 ^ 6 ∧ m < 256 ^ 16 := by
    intro g a m
    simp only [ExtraData.fits, decide_eq_true_eq]
  constructor
  · intro decoded
    unfold decodeExtraData at decoded
    split at decoded
    next fields =>
      by_cases length : fields.length = 28
      · rw [ite_eq_left length] at decoded
        cases decoded
        have firstLength : (fields.take 6).length = 6 := by simp [length]
        have secondLength : ((fields.drop 6).take 6).length = 6 := by simp [length]
        have thirdLength : (fields.drop 12).length = 16 := by simp [length]
        have firstFits := readBE_lt (fields.take 6)
        have secondFits := readBE_lt ((fields.drop 6).take 6)
        have thirdFits := readBE_lt (fields.drop 12)
        rw [firstLength] at firstFits
        rw [secondLength] at secondFits
        rw [thirdLength] at thirdFits
        refine ⟨(widths _ _ _).mpr ⟨firstFits, secondFits, thirdFits⟩, ?_⟩
        · have first := bytesBE_readBE (fields.take 6)
          have second := bytesBE_readBE ((fields.drop 6).take 6)
          have third := bytesBE_readBE (fields.drop 12)
          rw [firstLength] at first
          rw [secondLength] at second
          rw [thirdLength] at third
          simp only [encodeExtraData, first, second, third, List.cons_append, List.append_assoc]
          rw [show fields.drop 12 = (fields.drop 6).drop 6 by rw [List.drop_drop],
            List.take_append_drop, List.take_append_drop]
      · rw [ite_eq_right length] at decoded
        contradiction
    next => contradiction
  · rintro ⟨fits, rfl⟩
    obtain ⟨g, a, m⟩ := x
    obtain ⟨fitG, fitA, fitM⟩ := (widths g a m).mp fits
    have lengthG := bytesBE_length 6 g
    have lengthA := bytesBE_length 6 a
    simp only [encodeExtraData, List.cons_append, List.append_assoc, decodeExtraData]
    rw [ite_eq_left (by simp [bytesBE_length]), List.take_left' lengthG, List.drop_left' lengthG,
      List.take_left' lengthA, show (12 : Nat) = 6 + 6 from rfl, ← List.drop_drop,
      List.drop_left' lengthG, List.drop_left' lengthA, readBE_bytesBE, readBE_bytesBE,
      readBE_bytesBE, Nat.mod_eq_of_lt fitG, Nat.mod_eq_of_lt fitA, Nat.mod_eq_of_lt fitM]

/-- ENC-A-10c: bit s of missBitmap, for s below 128, is bit s mod 8 of extraData byte 28 − s / 8:
seat 0 is the low bit of the last byte and seat 127 the high bit of byte 13. -/
theorem encodeExtraData_missBit (x : ExtraData) {seat : Nat} (inRange : seat < 128) :
    (encodeExtraData x)[28 - seat / 8]?.map (fun byte ↦ byte.toNat.testBit (seat % 8)) =
      some (x.missBitmap.testBit seat) := by
  have front : (100 :: bytesBE 6 x.generation ++ bytesBE 6 x.anchorNumber).length = 13 := by
    simp [bytesBE_length]
  rw [encodeExtraData, List.getElem?_append_right (by rw [front]; omega), front,
    show 28 - seat / 8 - 13 = 16 - 1 - seat / 8 by omega,
    bytesBE_getElem? x.missBitmap (by omega)]
  simp only [Option.map_some, UInt8.toNat_ofNat', Option.some.injEq]
  rw [Nat.mod_mod, show (256 : Nat) = 2 ^ 8 from rfl, ← Nat.pow_mul, Nat.testBit_mod_two_pow,
    Nat.testBit_div_two_pow, Nat.mod_add_div]
  simp [Nat.mod_lt seat (by decide : 0 < 8)]

/-- STOR-B-21, STOR-B-23, STOR-B-24: a snapshot seat record whose fields fit their widths stores
ckX as word 1 and ckPrefix in bits 0–7 and power in bits 8–71 of word 2, and decodes to that key
and power. -/
theorem decodeSeat_pack {ckPrefix x power : Nat} (prefixFits : ckPrefix < 2 ^ 8)
    (xFits : x < limit256) (powerFits : power < 2 ^ 64) :
    decodeSeat (packSnapshotSeat ckPrefix x power) = some ⟨compressedKey ckPrefix x, power⟩ := by
  have packedFits : ckPrefix + 2 ^ 8 * power < 2 ^ 72 := by omega
  unfold decodeSeat packSnapshotSeat
  rw [ite_eq_left ⟨xFits, packedFits⟩, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt prefixFits,
    Nat.add_mul_div_left _ _ (by decide), Nat.div_eq_of_lt prefixFits, Nat.zero_add]

/-- STOR-B-21, STOR-B-23, STOR-B-24: a decoded record is the packing of its key's prefix and x
coordinate and its power, each within its field width, so a record has one decoding. -/
theorem decodeSeat_canonical {seat : SnapshotSeat} {member : Member}
    (decoded : decodeSeat seat = some member) :
    member.key / limit256 < 2 ^ 8 ∧ member.power < 2 ^ 64 ∧
      packSnapshotSeat (member.key / limit256) (member.key % limit256) member.power = seat := by
  unfold decodeSeat at decoded
  by_cases fits : seat.ckX < limit256 ∧ seat.packed < 2 ^ 72
  · rw [ite_eq_left fits] at decoded
    cases decoded
    have positive : 0 < limit256 := Nat.two_pow_pos 256
    have keyDiv : compressedKey (seat.packed % 2 ^ 8) seat.ckX / limit256 = seat.packed % 2 ^ 8 := by
      unfold compressedKey
      rw [Nat.add_comm, Nat.add_mul_div_right _ _ positive, Nat.div_eq_of_lt fits.1, Nat.zero_add]
    have keyMod : compressedKey (seat.packed % 2 ^ 8) seat.ckX % limit256 = seat.ckX := by
      unfold compressedKey
      rw [Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt fits.1]
    dsimp only
    rw [keyDiv, keyMod]
    refine ⟨Nat.mod_lt _ (by decide), by omega, ?_⟩
    unfold packSnapshotSeat
    rw [Nat.mod_add_div]
  · rw [ite_eq_right fits] at decoded
    contradiction

private theorem mapM_none {f : SnapshotSeat → Option Member} :
    ∀ {seats : List SnapshotSeat} {seat : SnapshotSeat}, seat ∈ seats → f seat = none →
      seats.mapM f = none
  | [], _, member, _ => absurd member List.not_mem_nil
  | first :: rest, seat, member, failed => by
    rw [List.mapM_cons]
    rcases List.mem_cons.mp member with rfl | member
    · simp [failed]
    · cases f first <;> simp [mapM_none member failed]

/-- STOR-B-21a, COMM-4.3-8: a stored record with a nonzero bit of word 2 outside ckPrefix and
power makes the candidate unusable. -/
theorem candidateMembers_wide_record {rules : Rules} {seats : List SnapshotSeat}
    {seat : SnapshotSeat} (stored : seat ∈ seats) (wide : 2 ^ 72 ≤ seat.packed) :
    candidateMembers rules seats = none := by
  have nonzero : (seat != default) = true := by
    apply bne_iff_ne.mpr
    intro empty
    have positive := Nat.lt_of_lt_of_le (Nat.two_pow_pos 72) wide
    rw [empty] at positive
    exact Nat.lt_irrefl 0 positive
  have failed : decodeSeat seat = none := by
    unfold decodeSeat
    exact ite_eq_right fun fits ↦ Nat.not_lt.mpr wide fits.2
  unfold candidateMembers
  by_cases count : seats.length ≠ seatCount
  · rw [ite_eq_left count]
  · rw [ite_eq_right count, mapM_none (List.mem_filter.mpr ⟨stored, nonzero⟩) failed]
    rfl

/-- ENC-A-36a: the preimage of n fallback keys is 3 + 2n ABI words: the tag, the offset, the
length and two words per key. -/
theorem fallbackKeysPreimage_length (keys : List Hash) :
    (fallbackKeysPreimage keys).length = 32 * (3 + 2 * keys.length) := by
  have pairs : ∀ keys : List Hash,
      (keys.flatMap fun key ↦ word (key / limit256) ++ word key).length = 64 * keys.length := by
    intro keys
    induction keys with
    | nil => rfl
    | cons key keys ih =>
      simp only [List.flatMap_cons, List.length_append, ih, word_length, List.length_cons]
      omega
  simp only [fallbackKeysPreimage, List.length_append, tagWord_length, word_length, pairs]
  omega

private theorem keyWords_injective : ∀ {as bs : List Hash}, (∀ k ∈ as, k / limit256 < limit256) →
    (∀ k ∈ bs, k / limit256 < limit256) →
    as.flatMap (fun key ↦ word (key / limit256) ++ word key) =
      bs.flatMap (fun key ↦ word (key / limit256) ++ word key) → as = bs
  | [], [], _, _, _ => rfl
  | [], b :: bs, _, _, same => by
    have lengths := congrArg List.length same
    simp only [List.flatMap_nil, List.flatMap_cons, List.length_append, List.length_nil,
      word_length] at lengths
    omega
  | a :: as, [], _, _, same => by
    have lengths := congrArg List.length same
    simp only [List.flatMap_nil, List.flatMap_cons, List.length_append, List.length_nil,
      word_length] at lengths
    omega
  | a :: as, b :: bs, smallA, smallB, same => by
    rw [List.flatMap_cons, List.flatMap_cons] at same
    obtain ⟨pair, rest⟩ := List.append_inj same (by simp [word_length])
    obtain ⟨high, low⟩ := List.append_inj pair (by simp [word_length])
    have highEq := word_inj high
    have lowEq := word_inj low
    rw [Nat.mod_eq_of_lt (smallA a (by simp)), Nat.mod_eq_of_lt (smallB b (by simp))] at highEq
    have keys : a = b := by
      rw [← Nat.div_add_mod a limit256, ← Nat.div_add_mod b limit256, highEq, lowEq]
    rw [keys, keyWords_injective (fun k member ↦ smallA k (by simp [member]))
      (fun k member ↦ smallB k (by simp [member])) rest]

private theorem validFallbackKeys_prefix {rules : Rules} {keys : List Hash}
    (valid : validFallbackKeys rules keys = true) : ∀ k ∈ keys, k / limit256 < limit256 := by
  intro k member
  simp only [validFallbackKeys, Bool.and_eq_true, List.all_eq_true] at valid
  have key := valid.2 k member
  simp only [validKey, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at key
  have four : 4 ≤ limit256 := Nat.pow_le_pow_right (n := 2) (by decide) (by decide : 2 ≤ 256)
  rcases key.1.1 with two | three
  · rw [two]
    exact Nat.lt_of_lt_of_le (by decide) four
  · rw [three]
    exact Nat.lt_of_lt_of_le (by decide) four

/-- ENC-A-36a, COMM-4.3-18: when the adapter is keccak over the ENC-A-36a preimage and keccak does
not collide on the preimages of two key lists, both open a fallbackKeysHash only if they are the
same list. -/
theorem fallback_opening_unique {rules : Rules} {keccak : Keccak256} {expectedHash : Hash}
    {first second : List Hash} {firstMembers secondMembers : List Member}
    (hashes : rules.HashesFallbackPreimage keccak)
    (binds : KeccakBinds keccak (fallbackKeysPreimage first) (fallbackKeysPreimage second))
    (openedFirst : fallback rules expectedHash first = some firstMembers)
    (openedSecond : fallback rules expectedHash second = some secondMembers) : first = second := by
  obtain ⟨hashFirst, validFirst, -, -⟩ := fallback_unitPower openedFirst
  obtain ⟨hashSecond, validSecond, -, -⟩ := fallback_unitPower openedSecond
  have preimages := binds (Fin.ext
    ((hashes first).symm.trans (hashFirst.trans (hashSecond.symm.trans (hashes second)))))
  unfold fallbackKeysPreimage at preimages
  have tails := (List.append_inj preimages
    (by simp only [List.length_append, tagWord_length, word_length])).2
  exact keyWords_injective (validFallbackKeys_prefix validFirst)
    (validFallbackKeys_prefix validSecond) tails

end Etna.Design.PerBlockCommittee
