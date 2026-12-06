-- | General typed-AST simplifications on `NeutralExpr`:
-- | 1. Immediate beta-reduction of `App (Abs ...) args` and `UncurriedApp (UncurriedAbs ...) args`.
-- | 2. Single-use `Branch` application commutation (`App (Branch ...) [arg]`), eliminating
-- |    monadic bind continuation closures (`Either`, `Maybe`, parsers, codecs).
-- | 3. Single-use `Let`-bound lambda inlining when the single occurrence is in direct call position.
-- | 4. Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested only via `OpIsTag`.
-- | 5. Record literal projection & non-escaping record `Let` scalar replacement.
-- | 6. Effect monad normalizations and `Effect.Ref` / `ST.Internal.modifyImpl` lowering to `PrimEffect`.
module Phpurs.Simplify (optimize) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl, foldr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendEffect(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorOrd(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

optimize :: BackendModule -> BackendModule
optimize mod =
  mod
    { bindings = map
        ( \g -> g
            { bindings = map (\(Tuple ident expr) -> Tuple ident (simplify 64 expr)) g.bindings }
        )
        mod.bindings
    }

type LetFrame = { ident :: Maybe Ident, level :: Level, value :: NeutralExpr }

data BranchTarget
  = BranchFail NeutralExpr
  | BranchLam (Array LetFrame) (Tuple (Maybe Ident) Level) (Array (Tuple (Maybe Ident) Level))
      NeutralExpr

simplify :: Int -> NeutralExpr -> NeutralExpr
simplify fuel (NeutralExpr syntax) =
  let
    descended = NeutralExpr (map (simplify fuel) syntax)
  in
    if fuel <= 0 then descended else step fuel descended

step :: Int -> NeutralExpr -> NeutralExpr
step fuel expr | fuel <= 0 = expr
step fuel expr@(NeutralExpr syntax) = case syntax of
  App fn args ->
    case tryLowerEffectRef expr of
      Just lowered -> simplify (fuel - 1) lowered
      Nothing -> case tryLowerCompose expr of
        Just composed -> simplify (fuel - 1) composed
        Nothing -> case betaReduceApp fn (NEA.toArray args) of
          Just reduced -> simplify (fuel - 1) reduced
          Nothing -> case commuteBranchApp fn (NEA.toArray args) of
            Just commuted -> simplify (fuel - 1) commuted
            Nothing -> expr

  UncurriedApp fn args ->
    case tryLowerEffectRef expr of
      Just lowered -> simplify (fuel - 1) lowered
      Nothing -> case peel fn of
        UncurriedAbs params body | A.length params == A.length args ->
          simplify (fuel - 1) (wrapLets (A.zip params args) body)
        _ -> expr

  Accessor target (GetProp prop) ->
    case tryProjectLitRecord target prop of
      Just projected -> simplify (fuel - 1) projected
      Nothing -> expr

  Let ident lvl val body ->
    if countLevel lvl body == 0 && isCheapPure val then
      simplify (fuel - 1) body
    else case peel val of
      Let id2 l2 v1 v2 | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
        let
          Tuple l2' v2' =
            if l2 == lvl then
              let
                fresh = Level (max (maxLevel val) (maxLevel body) + 1)
              in
                Tuple fresh (renameLevel l2 fresh v2)
            else Tuple l2 v2
        in
          simplify (fuel - 1) (NeutralExpr (Let id2 l2' v1 (NeutralExpr (Let ident lvl v2' body))))
      _ -> case peel body of
        EffectBind id2 l2 target innerBody
          | isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
              simplify (fuel - 1) (NeutralExpr (EffectBind id2 l2 val innerBody))
        EffectDefer deferred
          | isNeutralEffectNode val
          , EffectBind id2 l2 target innerBody <- peel deferred
          , isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
              simplify (fuel - 1)
                (NeutralExpr (EffectDefer (NeutralExpr (EffectBind id2 l2 val innerBody))))
        _ -> case tryElimRecordLet lvl val body of
          Just elim -> simplify (fuel - 1) elim
          Nothing -> case tryDeforestOrdLet lvl val body of
            Just deforested -> simplify (fuel - 1) deforested
            Nothing -> case tryInlineSingleCallLet lvl val body of
              Just inlined -> simplify (fuel - 1) inlined
              Nothing -> NeutralExpr (Let ident lvl val body)

  EffectBind ident lvl val body ->
    case peel val of
      EffectBind id2 l2 m k | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
        let
          Tuple l2' k' =
            if l2 == lvl then
              let
                fresh = Level (max (maxLevel val) (maxLevel body) + 1)
              in
                Tuple fresh (renameLevel l2 fresh k)
            else Tuple l2 k
        in
          simplify (fuel - 1)
            (NeutralExpr (EffectBind id2 l2' m (NeutralExpr (EffectBind ident lvl k' body))))
      Let id2 l2 v m
        | isNeutralEffectNode m && (l2 == lvl || not (Set.member l2 (freeLevels body))) ->
            let
              Tuple l2' m' =
                if l2 == lvl then
                  let
                    fresh = Level (max (maxLevel val) (maxLevel body) + 1)
                  in
                    Tuple fresh (renameLevel l2 fresh m)
                else Tuple l2 m
            in
              simplify (fuel - 1)
                (NeutralExpr (Let id2 l2' v (NeutralExpr (EffectBind ident lvl m' body))))
      EffectPure v | isNeutralEffectNode body ->
        simplify (fuel - 1) (NeutralExpr (Let ident lvl v body))
      _ -> expr

  PrimOp (Op1 (OpIsTag tag) arg) ->
    case ordTagOf tag, matchOrdImpl arg of
      Just cmpOp, Just { op, left, right } ->
        NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
      _, _ -> expr

  PrimOp (Op2 (OpIntOrd cmpOp) left right) ->
    case simplifyStringLenZeroCmp cmpOp left right of
      Just simplified -> simplified
      Nothing -> expr

  _ -> expr

peel :: NeutralExpr -> BackendSyntax NeutralExpr
peel (NeutralExpr (Typed _ inner)) = peel inner
peel (NeutralExpr (Syn.TypeApp inner _)) = peel inner
peel (NeutralExpr s) = s

wrapLets :: Array (Tuple (Tuple (Maybe Ident) Level) NeutralExpr) -> NeutralExpr -> NeutralExpr
wrapLets bindings body =
  foldr (\(Tuple (Tuple mbId lvl) arg) acc -> NeutralExpr (Let mbId lvl arg acc)) body bindings

rewrapLetFrames :: Array LetFrame -> NeutralExpr -> NeutralExpr
rewrapLetFrames frames body =
  foldr (\f acc -> NeutralExpr (Let f.ident f.level f.value acc)) body frames

simplifyStringLenZeroCmp :: BackendOperatorOrd -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
simplifyStringLenZeroCmp cmpOp left right =
  case matchStringLen left, isZeroLit right of
    Just s, true -> case cmpOp of
      OpEq -> Just (strCmp OpEq s)
      OpLte -> Just (strCmp OpEq s)
      OpNotEq -> Just (strCmp OpNotEq s)
      OpGt -> Just (strCmp OpNotEq s)
      _ -> Nothing
    _, _ -> case isZeroLit left, matchStringLen right of
      true, Just s -> case cmpOp of
        OpEq -> Just (strCmp OpEq s)
        OpGte -> Just (strCmp OpEq s)
        OpNotEq -> Just (strCmp OpNotEq s)
        OpLt -> Just (strCmp OpNotEq s)
        _ -> Nothing
      _, _ -> Nothing
  where
  strCmp op s = NeutralExpr (PrimOp (Op2 (OpStringOrd op) s (NeutralExpr (Lit (LitString "")))))
  isZeroLit e = case peel e of
    Lit (LitInt 0) -> true
    _ -> false
  matchStringLen e = case peel e of
    App fn args
      | [ s ] <- NEA.toArray args -> case peel fn of
          Var (Qualified (Just (ModuleName m)) (Ident "length"))
            | m == "Data.String.CodeUnits" || m == "Data.String.CodePoints" -> Just s
          _ -> Nothing
    _ -> Nothing

tryLowerCompose :: NeutralExpr -> Maybe NeutralExpr
tryLowerCompose expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Control.Semigroupoid")) (Ident "composeImpl"))
        | [ f, g, x ] <- A.take 3 allArgs ->
            let
              inner = NeutralExpr (App g (NEA.singleton x))
              applied = NeutralExpr (App f (NEA.singleton inner))
            in
              case NEA.fromArray (A.drop 3 allArgs) of
                Just rest -> Just (NeutralExpr (App applied rest))
                Nothing -> Just applied
      _ -> Nothing
  where
  collectFlatApps e = case peel e of
    App fn args ->
      let
        Tuple h earlier = collectFlatApps fn
      in
        Tuple h (earlier <> NEA.toArray args)
    _ -> Tuple e []

betaReduceApp :: NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
betaReduceApp fn args = case peel fn of
  Abs params body ->
    let
      ps = NEA.toArray params
      pLen = A.length ps
      aLen = A.length args
    in
      if aLen == 0 then Nothing
      else if pLen == aLen then
        Just (wrapLets (A.zip ps args) body)
      else if pLen > aLen then
        case NEA.fromArray (A.drop aLen ps) of
          Just remParams ->
            Just (wrapLets (A.zip (A.take aLen ps) args) (NeutralExpr (Abs remParams body)))
          Nothing -> Nothing
      else
        case NEA.fromArray (A.drop pLen args) of
          Just remArgs ->
            Just (wrapLets (A.zip ps (A.take pLen args)) (NeutralExpr (App body remArgs)))
          Nothing -> Nothing
  _ -> Nothing

-- | Push a single-argument application into a `Branch` when every branch is
-- | either `Fail` or a lambda (possibly wrapped in `Let` bindings) and at most
-- | one branch actually uses the applied argument. This avoids code duplication
-- | while eliminating continuation closures in monadic `Either`/`Maybe` binds.
commuteBranchApp :: NeutralExpr -> Array NeutralExpr -> Maybe NeutralExpr
commuteBranchApp fn args = case args of
  [ arg ] -> case peel fn of
    Branch pairs def -> do
      parsedPairs <- traversePair (NEA.toArray pairs)
      parsedDef <- classifyBranch def
      let allTargets = A.snoc (map _.target parsedPairs) parsedDef
      let usedCount = A.length (A.filter targetUsesParam allTargets)
      if usedCount > 1 then Nothing
      else
        let
          argFvs = freeLevels arg
          captureSafe = A.all (targetCaptureSafe argFvs) allTargets
        in
          if not captureSafe then Nothing
          else do
            newPairsArr <- pure (map (\p -> Pair p.cond (applyTarget arg p.target)) parsedPairs)
            newPairs <- NEA.fromArray newPairsArr
            pure (NeutralExpr (Branch newPairs (applyTarget arg parsedDef)))
    _ -> Nothing
  _ -> Nothing
  where
  traversePair arr = go arr []
    where
    go xs acc = case A.uncons xs of
      Nothing -> Just acc
      Just { head: Pair cond body, tail } -> case classifyBranch body of
        Just target -> go tail (A.snoc acc { cond, target })
        Nothing -> Nothing

  classifyBranch expr = go [] expr
    where
    go frames e = case peel e of
      Fail _ -> Just (BranchFail (rewrapLetFrames frames e))
      Let ident lvl val inner -> go (A.snoc frames { ident, level: lvl, value: val }) inner
      Abs params body -> case A.uncons (NEA.toArray params) of
        Just { head, tail } -> Just (BranchLam frames head tail body)
        Nothing -> Nothing
      _ -> Nothing

  targetUsesParam = case _ of
    BranchFail _ -> false
    BranchLam _ (Tuple _ lvl) _ body -> countLevel lvl body > 0

  targetCaptureSafe argFvs = case _ of
    BranchFail _ -> true
    BranchLam frames (Tuple _ lvl) _ body ->
      countLevel lvl body == 0
        || Set.isEmpty (Set.intersection argFvs (Set.fromFoldable (map _.level frames)))

  applyTarget arg = case _ of
    BranchFail e -> e
    BranchLam frames (Tuple mbId lvl) restParams body ->
      let
        body' = case NEA.fromArray restParams of
          Just rem -> NeutralExpr (Abs rem body)
          Nothing -> body
      in
        if countLevel lvl body == 0 then
          rewrapLetFrames frames body'
        else
          rewrapLetFrames frames (NeutralExpr (Let mbId lvl arg body'))

-- | Inline a `Let`-bound lambda (`Abs` or `UncurriedAbs`) when it is referenced
-- | exactly once in direct call position outside any nested lambda/LetRec and
-- | free of variable capture.
tryInlineSingleCallLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineSingleCallLet lvl val body = case peel val of
  Abs _ _ -> inlineIfSafe
  UncurriedAbs _ _ -> inlineIfSafe
  _ -> Nothing
  where
  inlineIfSafe =
    if countLevel lvl body /= 1 then Nothing
    else
      let
        valFvs = freeLevels val
      in
        replaceSingleCall lvl val valFvs body

replaceSingleCall :: Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
replaceSingleCall target replacement repFvs expr@(NeutralExpr syntax) =
  if countLevel target expr == 0 then Nothing
  else case syntax of
    App fn args ->
      if isTarget fn && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
        Just (NeutralExpr (App replacement args))
      else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) (NEA.toArray args) then
        map (\fn' -> NeutralExpr (App fn' args)) (replaceSingleCall target replacement repFvs fn)
      else if countLevel target fn == 0 then
        map (\args' -> NeutralExpr (App fn args')) (replaceInNonEmpty args)
      else Nothing

    UncurriedApp fn args ->
      if isTarget fn && A.all (\a -> countLevel target a == 0) args then
        Just (NeutralExpr (UncurriedApp replacement args))
      else if countLevel target fn == 1 && A.all (\a -> countLevel target a == 0) args then
        map (\fn' -> NeutralExpr (UncurriedApp fn' args))
          (replaceSingleCall target replacement repFvs fn)
      else if countLevel target fn == 0 then
        map (\args' -> NeutralExpr (UncurriedApp fn args')) (replaceInArray args)
      else Nothing

    Let ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (Let ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (Let ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing

    EffectBind ident bLvl val' body' ->
      if countLevel target val' == 1 && countLevel target body' == 0 then
        map (\v -> NeutralExpr (EffectBind ident bLvl v body'))
          (replaceSingleCall target replacement repFvs val')
      else if countLevel target val' == 0 && bLvl /= target && not (Set.member bLvl repFvs) then
        map (\b -> NeutralExpr (EffectBind ident bLvl val' b))
          (replaceSingleCall target replacement repFvs body')
      else Nothing

    EffectPure e ->
      map (\e' -> NeutralExpr (EffectPure e')) (replaceSingleCall target replacement repFvs e)

    Typed ty e ->
      map (\e' -> NeutralExpr (Typed ty e')) (replaceSingleCall target replacement repFvs e)

    Syn.TypeApp e ty ->
      map (\e' -> NeutralExpr (Syn.TypeApp e' ty)) (replaceSingleCall target replacement repFvs e)

    Branch pairs def ->
      let
        pairsArr = NEA.toArray pairs
        inDef = countLevel target def == 1
        inPairs = A.all (\(Pair c b) -> countLevel target c == 0 && countLevel target b == 0)
          pairsArr
      in
        if inDef && inPairs then
          map (\d -> NeutralExpr (Branch pairs d)) (replaceSingleCall target replacement repFvs def)
        else if not inDef then
          replaceInPairs pairsArr >>= \ps ->
            NEA.fromArray ps <#> \nePs -> NeutralExpr (Branch nePs def)
        else Nothing

    _ -> Nothing
  where
  isTarget e = case peel e of
    Local _ l -> l == target
    _ -> false

  replaceInArray arr = go 0
    where
    go i
      | i >= A.length arr = Nothing
      | otherwise = case A.index arr i of
          Just el | countLevel target el == 1 ->
            replaceSingleCall target replacement repFvs el >>= \el' -> A.updateAt i el' arr
          _ -> go (i + 1)

  replaceInNonEmpty nea = replaceInArray (NEA.toArray nea) >>= NEA.fromArray

  replaceInPairs arr = go 0
    where
    go i
      | i >= A.length arr = Nothing
      | otherwise = case A.index arr i of
          Just (Pair c b) | countLevel target c == 1 && countLevel target b == 0 ->
            replaceSingleCall target replacement repFvs c >>= \c' ->
              A.updateAt i (Pair c' b) arr
          Just (Pair c b) | countLevel target c == 0 && countLevel target b == 1 ->
            replaceSingleCall target replacement repFvs b >>= \b' ->
              A.updateAt i (Pair c b') arr
          _ -> go (i + 1)

-- | Deforest `let c = ord<T>Impl LT EQ GT a b in ...` when `c` is only inspected
-- | via `OpIsTag Data.Ordering.{LT,EQ,GT}`.
tryDeforestOrdLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryDeforestOrdLet lvl val body = do
  { op, left, right } <- matchOrdImpl val
  if countLevel lvl body == 0 || not (allUsesAreOrdTag lvl body) then Nothing
  else
    let
      nextLvl = maxLevel body + 1
      leftAtomic = isAtomicSafe left body
      rightAtomic = isAtomicSafe right body
      lLvl = Level nextLvl
      rLvl = Level (nextLvl + 1)
      aExpr = if leftAtomic then left else NeutralExpr (Local Nothing lLvl)
      bExpr = if rightAtomic then right else NeutralExpr (Local Nothing rLvl)
      rewritten = replaceOrdTags lvl op aExpr bExpr body
      withRight =
        if rightAtomic then rewritten else NeutralExpr (Let Nothing rLvl right rewritten)
      withLeft =
        if leftAtomic then withRight else NeutralExpr (Let Nothing lLvl left withRight)
    in
      Just withLeft

matchOrdImpl
  :: NeutralExpr
  -> Maybe
       { op :: BackendOperatorOrd -> BackendOperator2, left :: NeutralExpr, right :: NeutralExpr }
matchOrdImpl expr =
  let
    Tuple head args = flattenNeutralCall expr
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)), [ lt, eq, gt, left, right ]
        | isOrdering "LT" lt && isOrdering "EQ" eq && isOrdering "GT" gt ->
            map (\op -> { op, left, right }) (ordImplOpFor name)
      Accessor dict (GetProp "compare"), [ left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      Var (Qualified (Just (ModuleName "Data.Ord")) (Ident "compare")), [ dict, left, right ] ->
        map (\op -> { op, left, right }) (ordDictOpFor dict)
      _, _ -> Nothing
  where
  ordImplOpFor = case _ of
    "ordIntImpl" -> Just OpIntOrd
    "ordNumberImpl" -> Just OpNumberOrd
    "ordStringImpl" -> Just OpStringOrd
    "ordCharImpl" -> Just OpCharOrd
    "ordBooleanImpl" -> Just OpBooleanOrd
    _ -> Nothing

  ordDictOpFor d = case peel d of
    Var (Qualified (Just (ModuleName "Data.Ord")) (Ident name)) -> case name of
      "ordInt" -> Just OpIntOrd
      "ordNumber" -> Just OpNumberOrd
      "ordString" -> Just OpStringOrd
      "ordChar" -> Just OpCharOrd
      "ordBoolean" -> Just OpBooleanOrd
      _ -> Nothing
    _ -> Nothing

  isOrdering tag e = case peel e of
    CtorSaturated (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) _ _ _ [] ->
      name == tag
    Var (Qualified (Just (ModuleName "Data.Ordering")) (Ident name)) ->
      name == tag
    _ -> false

flattenNeutralCall :: NeutralExpr -> Tuple NeutralExpr (Array NeutralExpr)
flattenNeutralCall e = case peel e of
  App fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray as)
  UncurriedApp fn as ->
    let
      Tuple innerFn innerArgs = flattenNeutralCall fn
    in
      Tuple innerFn (innerArgs <> as)
  _ -> Tuple e []

renameLevel :: Level -> Level -> NeutralExpr -> NeutralExpr
renameLevel oldLvl newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local id l -> NeutralExpr (Local id (if l == oldLvl then newLvl else l))
    Let id l val body ->
      NeutralExpr (Let id l (go val) (if l == oldLvl then body else go body))
    EffectBind id l val body ->
      NeutralExpr (EffectBind id l (go val) (if l == oldLvl then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == oldLvl) params then body else go body)
        )
    LetRec l binds body ->
      if l == oldLvl then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

isLocalLevel :: Level -> NeutralExpr -> Boolean
isLocalLevel target e = case peel e of
  Local _ l -> l == target
  _ -> false

isNeutralEffectNode :: NeutralExpr -> Boolean
isNeutralEffectNode e = case peel e of
  EffectBind _ _ _ _ -> true
  EffectPure _ -> true
  PrimEffect _ -> true
  UncurriedEffectApp _ _ -> true
  Let _ _ _ body -> isNeutralEffectNode body
  LetRec _ _ body -> isNeutralEffectNode body
  _ -> false

isCheapPure :: NeutralExpr -> Boolean
isCheapPure e = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitArray xs) -> A.all isCheapPure xs
  Lit (LitRecord props) -> A.all (\(Prop _ v) -> isCheapPure v) props
  Local _ _ -> true
  PrimUndefined -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  UncurriedEffectAbs _ _ -> true
  CtorDef _ _ _ _ -> true
  CtorSaturated _ _ _ _ args -> A.all (\(Tuple _ v) -> isCheapPure v) args
  _ -> false

-- | Direct field projection on a record literal when all dropped fields are cheap & pure.
tryProjectLitRecord :: NeutralExpr -> String -> Maybe NeutralExpr
tryProjectLitRecord target prop = case peel target of
  Lit (LitRecord props) ->
    let
      found = A.find (\(Prop k _) -> k == prop) props
      othersPure = A.all (\(Prop k v) -> k == prop || isCheapPure v) props
    in
      case found of
        Just (Prop _ v) | othersPure -> Just v
        _ -> Nothing
  _ -> Nothing

-- | Scalar-replace a `Let`-bound record literal when every use in `body` is a
-- | direct `GetProp` field projection and unused fields are cheap & pure.
tryElimRecordLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimRecordLet lvl val body = case peel val of
  Lit (LitRecord props) | countLevel lvl body > 0 && allUsesAreRecordGetProp lvl body ->
    let
      usedKeys = collectRecordGetProps lvl body
      propMap = Map.fromFoldable (map (\(Prop k v) -> Tuple k v) props)
      allUsedPresent = A.all (\k -> Map.member k propMap) (A.fromFoldable usedKeys)
      unusedPure = A.all (\(Prop k v) -> Set.member k usedKeys || isCheapPure v) props
    in
      if not (allUsedPresent && unusedPure) then Nothing
      else
        let
          startLvl = max (maxLevel val) (maxLevel body) + 1
          built = foldl
            ( \acc (Prop k v) ->
                if not (Set.member k usedKeys) then acc
                else if isAtomicSafe v body then
                  acc { fieldExprs = Map.insert k v acc.fieldExprs }
                else
                  let
                    fLvl = Level acc.nextLvl
                  in
                    { nextLvl: acc.nextLvl + 1
                    , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                    , fieldExprs: Map.insert k (NeutralExpr (Local Nothing fLvl)) acc.fieldExprs
                    }
            )
            { nextLvl: startLvl, frames: [], fieldExprs: Map.empty }
            props
          rewritten = replaceRecordGetProps lvl built.fieldExprs body
        in
          Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreRecordGetProp :: Level -> NeutralExpr -> Boolean
allUsesAreRecordGetProp target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  Accessor arg (GetProp _) | isLocalLevel target arg -> true
  Let _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  EffectBind _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreRecordGetProp target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreRecordGetProp target v) (NEA.toArray binds) &&
          allUsesAreRecordGetProp target body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreRecordGetProp target child) true other

collectRecordGetProps :: Level -> NeutralExpr -> Set String
collectRecordGetProps target (NeutralExpr syntax) = case syntax of
  Accessor arg (GetProp k) | isLocalLevel target arg -> Set.singleton k
  Let _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  EffectBind _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Set.empty
    else collectRecordGetProps target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  LetRec l binds body ->
    if l == target then Set.empty
    else Set.union
      ( foldl (\s (Tuple _ v) -> Set.union s (collectRecordGetProps target v)) Set.empty
          (NEA.toArray binds)
      )
      (collectRecordGetProps target body)
  other ->
    foldl (\s child -> Set.union s (collectRecordGetProps target child)) Set.empty other

replaceRecordGetProps :: Level -> Map String NeutralExpr -> NeutralExpr -> NeutralExpr
replaceRecordGetProps target fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetProp k)
      | isLocalLevel target arg
      , Just rep <- Map.lookup k fieldExprs -> rep
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

-- | Lower saturated `Effect.Ref` and `ST.Internal.modifyImpl`/`modify'` calls
-- | directly to `PrimEffect`, eliminating FFI wrappers, closures and `{state, value}` boxes.
tryLowerEffectRef :: NeutralExpr -> Maybe NeutralExpr
tryLowerEffectRef expr =
  let
    Tuple head args = flattenNeutralCall expr
    nextL = maxLevel expr + 1
    isLocal e = case peel e of
      Local _ _ -> true
      _ -> false
    isLocalOrAbs e = case peel e of
      Local _ _ -> true
      Abs _ _ -> true
      UncurriedAbs _ _ -> true
      _ -> false
    bindIf cond lvl e body =
      if cond then body else NeutralExpr (Let Nothing lvl e body)
  in
    case peel head, args of
      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident name)), [ val ]
        | name == "_new" || name == "new" ->
            Just (NeutralExpr (PrimEffect (EffectRefNew val)))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "read")), [ ref ] ->
        Just (NeutralExpr (PrimEffect (EffectRefRead ref)))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "write")), [ val, ref ] ->
        let
          lVal = Level nextL
          lRef = Level (nextL + 1)
          lW = Level (nextL + 2)
          refLocal = isLocal ref
          valExpr = if refLocal then val else NeutralExpr (Local Nothing lVal)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lW
                  (NeutralExpr (PrimEffect (EffectRefWrite refExpr valExpr)))
                  (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
              )
        in
          Just (bindIf refLocal lVal val (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify_")), [ f, ref ] ->
        let
          lF = Level nextL
          lRef = Level (nextL + 1)
          lCur = Level (nextL + 2)
          lW = Level (nextL + 3)
          fDirect = isLocalOrAbs f
          refLocal = isLocal ref
          fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                  ( NeutralExpr
                      ( EffectBind Nothing lW
                          ( NeutralExpr
                              ( PrimEffect
                                  ( EffectRefWrite refExpr
                                      ( NeutralExpr
                                          ( App fExpr
                                              (NEA.singleton (NeutralExpr (Local Nothing lCur)))
                                          )
                                      )
                                  )
                              )
                          )
                          (NeutralExpr (EffectPure (NeutralExpr PrimUndefined)))
                      )
                  )
              )
        in
          Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName "Effect.Ref")) (Ident "modify")), [ f, ref ] ->
        let
          lF = Level nextL
          lRef = Level (nextL + 1)
          lCur = Level (nextL + 2)
          lNext = Level (nextL + 3)
          lW = Level (nextL + 4)
          fDirect = isLocalOrAbs f
          refLocal = isLocal ref
          fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
          refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
          core =
            NeutralExpr
              ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                  ( NeutralExpr
                      ( Let Nothing lNext
                          ( NeutralExpr
                              (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
                          )
                          ( NeutralExpr
                              ( EffectBind Nothing lW
                                  ( NeutralExpr
                                      ( PrimEffect
                                          ( EffectRefWrite refExpr
                                              (NeutralExpr (Local Nothing lNext))
                                          )
                                      )
                                  )
                                  (NeutralExpr (EffectPure (NeutralExpr (Local Nothing lNext))))
                              )
                          )
                      )
                  )
              )
        in
          Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      Var (Qualified (Just (ModuleName modName)) (Ident name)), [ f, ref ]
        | (modName == "Effect.Ref" || modName == "Control.Monad.ST.Internal")
        , (name == "modifyImpl" || name == "modify'") ->
            let
              lF = Level nextL
              lRef = Level (nextL + 1)
              lCur = Level (nextL + 2)
              lRes = Level (nextL + 3)
              lW = Level (nextL + 4)
              fDirect = isLocalOrAbs f
              refLocal = isLocal ref
              fExpr = if fDirect then f else NeutralExpr (Local Nothing lF)
              refExpr = if refLocal then ref else NeutralExpr (Local Nothing lRef)
              resLocal = NeutralExpr (Local Nothing lRes)
              core =
                NeutralExpr
                  ( EffectBind Nothing lCur (NeutralExpr (PrimEffect (EffectRefRead refExpr)))
                      ( NeutralExpr
                          ( Let Nothing lRes
                              ( NeutralExpr
                                  (App fExpr (NEA.singleton (NeutralExpr (Local Nothing lCur))))
                              )
                              ( NeutralExpr
                                  ( EffectBind Nothing lW
                                      ( NeutralExpr
                                          ( PrimEffect
                                              ( EffectRefWrite refExpr
                                                  ( NeutralExpr
                                                      (Accessor resLocal (GetProp "state"))
                                                  )
                                              )
                                          )
                                      )
                                      ( NeutralExpr
                                          ( EffectPure
                                              (NeutralExpr (Accessor resLocal (GetProp "value")))
                                          )
                                      )
                                  )
                              )
                          )
                      )
                  )
            in
              Just (bindIf fDirect lF f (bindIf refLocal lRef ref core))

      _, _ -> Nothing

ordTagOf :: Qualified Ident -> Maybe BackendOperatorOrd
ordTagOf = case _ of
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "LT") -> Just OpLt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "GT") -> Just OpGt
  Qualified (Just (ModuleName "Data.Ordering")) (Ident "EQ") -> Just OpEq
  _ -> Nothing

allUsesAreOrdTag :: Level -> NeutralExpr -> Boolean
allUsesAreOrdTag target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  PrimOp (Op1 (OpIsTag tag) arg)
    | Just _ <- ordTagOf tag
    , Local _ l <- peel arg
    , l == target -> true
  Let _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  EffectBind _ l val body ->
    allUsesAreOrdTag target val && (l == target || allUsesAreOrdTag target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreOrdTag target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreOrdTag target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreOrdTag target v) (NEA.toArray binds) && allUsesAreOrdTag
          target
          body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreOrdTag target child) true other

replaceOrdTags
  :: Level
  -> (BackendOperatorOrd -> BackendOperator2)
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
replaceOrdTags target op left right = go
  where
  go (NeutralExpr syntax) = case syntax of
    PrimOp (Op1 (OpIsTag tag) arg)
      | Just cmpOp <- ordTagOf tag
      , Local _ l <- peel arg
      , l == target ->
          NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
    Let ident l val body ->
      NeutralExpr (Let ident l (go val) (if l == target then body else go body))
    EffectBind ident l val body ->
      NeutralExpr (EffectBind ident l (go val) (if l == target then body else go body))
    Abs params body ->
      NeutralExpr
        ( Abs params
            (if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then body else go body)
        )
    UncurriedAbs params body ->
      NeutralExpr
        ( UncurriedAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    UncurriedEffectAbs params body ->
      NeutralExpr
        ( UncurriedEffectAbs params
            (if A.any (\(Tuple _ l) -> l == target) params then body else go body)
        )
    LetRec l binds body ->
      if l == target then NeutralExpr (LetRec l binds body)
      else NeutralExpr (LetRec l (map (\(Tuple id v) -> Tuple id (go v)) binds) (go body))
    other -> NeutralExpr (map go other)

isAtomicSafe :: NeutralExpr -> NeutralExpr -> Boolean
isAtomicSafe e body = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitBoolean _) -> true
  Lit (LitChar _) -> true
  Lit (LitString _) -> true
  Local _ l -> not (bindsLevel l body)
  _ -> false

bindsLevel :: Level -> NeutralExpr -> Boolean
bindsLevel target (NeutralExpr syntax) = case syntax of
  Let _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  EffectBind _ l val body -> l == target || bindsLevel target val || bindsLevel target body
  Abs params body -> A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || bindsLevel target
    body
  UncurriedAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target body
  UncurriedEffectAbs params body -> A.any (\(Tuple _ l) -> l == target) params || bindsLevel target
    body
  LetRec l binds body ->
    l == target || A.any (\(Tuple _ v) -> bindsLevel target v) (NEA.toArray binds) || bindsLevel
      target
      body
  other -> foldl (\acc child -> acc || bindsLevel target child) false other

maxLevel :: NeutralExpr -> Int
maxLevel (NeutralExpr syntax) = case syntax of
  Local _ l -> unwrap l
  Let _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  EffectBind _ l val body -> max (unwrap l) (max (maxLevel val) (maxLevel body))
  Abs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 (NEA.toArray params)) (maxLevel body)
  UncurriedAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  UncurriedEffectAbs params body ->
    max (foldl (\m (Tuple _ l) -> max m (unwrap l)) 0 params) (maxLevel body)
  LetRec l binds body ->
    max (unwrap l)
      (max (foldl (\m (Tuple _ v) -> max m (maxLevel v)) 0 (NEA.toArray binds)) (maxLevel body))
  other -> foldl (\m child -> max m (maxLevel child)) 0 other

countLevel :: Level -> NeutralExpr -> Int
countLevel target (NeutralExpr syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  EffectBind _ l val body ->
    countLevel target val + (if l == target then 0 else countLevel target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0 else countLevel target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then 0 else countLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countLevel target v) 0 (NEA.toArray binds)
      + countLevel target body
  other -> foldl (\acc child -> acc + countLevel target child) 0 other

freeLevels :: NeutralExpr -> Set Level
freeLevels = go Set.empty
  where
  go bound (NeutralExpr syntax) = case syntax of
    Local _ l -> if Set.member l bound then Set.empty else Set.singleton l
    Let _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    EffectBind _ l val body -> Set.union (go bound val) (go (Set.insert l bound) body)
    Abs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound (NEA.toArray params)
      in
        go bound' body
    UncurriedAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    UncurriedEffectAbs params body ->
      let
        bound' = foldl (\s (Tuple _ l) -> Set.insert l s) bound params
      in
        go bound' body
    LetRec l binds body ->
      let
        bound' = Set.insert l bound
      in
        Set.union
          (foldl (\s (Tuple _ v) -> Set.union s (go bound' v)) Set.empty (NEA.toArray binds))
          (go bound' body)
    other -> foldl (\s child -> Set.union s (go bound child)) Set.empty other
