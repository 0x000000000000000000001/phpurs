-- | Lower `Control.Semigroupoid.composeImpl` applications into direct calls
-- | and single-argument lambdas.
module Phpurs.TastPass.Simplify.Compose (tryLowerCompose) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.Names (isUpperStart)
import Phpurs.TastPass.Common.NeutralExpr (LetFrame, collectFlatApps, peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope (maxLevel)
import Phpurs.TastPass.Simplify.Support (isPureAllocOrAtom)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level(..))

tryLowerCompose :: ModuleName -> NeutralExpr -> Maybe NeutralExpr
tryLowerCompose modName expr =
  let
    Tuple head allArgs = collectFlatApps expr
  in
    case peel head of
      Var (Qualified (Just (ModuleName "Control.Semigroupoid")) (Ident "composeImpl")) ->
        case A.length allArgs of
          n | n >= 3, [ f, g, x ] <- A.take 3 allArgs ->
            let
              applied
                | isIdentityFn modName f = NeutralExpr (App g (NEA.singleton x))
                | isIdentityFn modName g = NeutralExpr (App f (NEA.singleton x))
                | otherwise =
                    let
                      inner = NeutralExpr (App g (NEA.singleton x))
                    in
                      NeutralExpr (App f (NEA.singleton inner))
            in
              case NEA.fromArray (A.drop 3 allArgs) of
                Just rest -> Just (NeutralExpr (App applied rest))
                Nothing -> Just applied
          2 | [ f, g ] <- allArgs -> lowerComposeBinary modName f g
          _ -> Nothing
      _ -> Nothing

lowerComposeBinary :: ModuleName -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
lowerComposeBinary modName f g
  | isIdentityFn modName f = Just g
  | isIdentityFn modName g = Just f
  | otherwise = case peel f of
      Abs params fBody | [ Tuple mbP pLvl ] <- NEA.toArray params ->
        Just (lowerComposeAbs f g mbP pLvl fBody)
      _ | isSimpleCallee f && isSimpleCallee g ->
        let
          xLvl = Level (max (maxLevel f) (maxLevel g) + 1)
          xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
          xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
        in
          Just
            ( NeutralExpr
                ( Abs (NEA.singleton xBinder)
                    (NeutralExpr (App f (NEA.singleton (NeutralExpr (App g (NEA.singleton xRef))))))
                )
            )
      _ -> lowerComposeCtorApp f g

lowerComposeAbs
  :: NeutralExpr -> NeutralExpr -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr
lowerComposeAbs f g mbP pLvl fBody =
  let
    xLvl = Level (max (maxLevel f) (maxLevel g) + 1)
    xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
    xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
  in
    if isImmediateValue g then
      NeutralExpr
        ( Abs (NEA.singleton xBinder)
            (NeutralExpr (Let mbP pLvl (NeutralExpr (App g (NEA.singleton xRef))) fBody))
        )
    else
      let
        gLvl = Level (unwrap xLvl + 1)
        gRef = NeutralExpr (Local (Just (Ident "__cmp_g")) gLvl)
      in
        NeutralExpr
          ( Let (Just (Ident "__cmp_g")) gLvl g
              ( NeutralExpr
                  ( Abs (NEA.singleton xBinder)
                      ( NeutralExpr
                          (Let mbP pLvl (NeutralExpr (App gRef (NEA.singleton xRef))) fBody)
                      )
                  )
              )
          )

-- | Lower `(fHead fArgs) <<< g` while preserving left-to-right argument-then-`g`
-- | evaluation order via hoisted `Let` frames.
lowerComposeCtorApp :: NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
lowerComposeCtorApp f g =
  let
    Tuple fHead fArgs = collectFlatApps f
    isCombinator = isPureCombinatorHead fHead fArgs
  in
    if
      not (A.null fArgs) && A.length fArgs <= 4
        && (isPureCtorHead fHead fArgs || (isCombinator && isSimpleCallee g)) then
      let
        base0 = max (maxLevel f) (maxLevel g) + 1
        boundArgs = foldl (bindComposeArg isCombinator) { next: base0, frames: [], refs: [] } fArgs
        gBound = bindComposeG boundArgs g
        xLvl = Level gBound.next
        xBinder = Tuple (Just (Ident "__cmp_x")) xLvl
        xRef = NeutralExpr (Local (Just (Ident "__cmp_x")) xLvl)
        innerCall = NeutralExpr (App gBound.ref (NEA.singleton xRef))
      in
        ( \fullArgs ->
            rewrapLetFrames gBound.frames
              (NeutralExpr (Abs (NEA.singleton xBinder) (NeutralExpr (App fHead fullArgs))))
        ) <$> NEA.fromArray (A.snoc boundArgs.refs innerCall)
    else Nothing

type ComposeBoundArgs = { next :: Int, frames :: Array LetFrame, refs :: Array NeutralExpr }

bindComposeArg :: Boolean -> ComposeBoundArgs -> NeutralExpr -> ComposeBoundArgs
bindComposeArg isCombinator acc arg =
  if isSimpleCallee arg || isCheapLit arg || (isCombinator && isImmediateValue arg) then
    acc { refs = A.snoc acc.refs arg }
  else
    let
      lvl = Level acc.next
      id = Just (Ident ("__cmp_a" <> show (A.length acc.frames)))
    in
      { next: acc.next + 1
      , frames: A.snoc acc.frames { ident: id, level: lvl, value: arg }
      , refs: A.snoc acc.refs (NeutralExpr (Local id lvl))
      }

bindComposeG
  :: ComposeBoundArgs
  -> NeutralExpr
  -> { next :: Int, frames :: Array LetFrame, ref :: NeutralExpr }
bindComposeG boundArgs g =
  if isSimpleCallee g then { next: boundArgs.next, frames: boundArgs.frames, ref: g }
  else
    let
      gLvl = Level boundArgs.next
      gId = Just (Ident "__cmp_g")
    in
      { next: boundArgs.next + 1
      , frames: A.snoc boundArgs.frames { ident: gId, level: gLvl, value: g }
      , ref: NeutralExpr (Local gId gLvl)
      }

isPureCombinatorHead :: NeutralExpr -> Array NeutralExpr -> Boolean
isPureCombinatorHead h args = case peel h of
  Var (Qualified (Just (ModuleName mod)) (Ident name)) -> case mod, name, A.length args of
    "Data.Foldable", "foldlArray", 2 -> true
    "Data.Foldable", "foldrArray", 2 -> true
    "Data.FoldableWithIndex", "foldlWithIndexArray", 2 -> true
    "Data.Functor", "arrayMap", 1 -> true
    "Data.FunctorWithIndex", "mapWithIndexArray", 1 -> true
    "Data.Array", "filterImpl", 1 -> true
    "Data.Array", "concatMap", 1 -> true
    _, _, _ -> false
  _ -> false

isIdentityFn :: ModuleName -> NeutralExpr -> Boolean
isIdentityFn modName e = isIdentityAbs e || isCoerceIdentity modName e

isCoerceIdentity :: ModuleName -> NeutralExpr -> Boolean
isCoerceIdentity modName e = case peel e of
  Var (Qualified (Just (ModuleName "Unsafe.Coerce")) (Ident "unsafeCoerce")) ->
    modName /= ModuleName "Unsafe.Coerce"
  App fn args
    | modName /= ModuleName "Safe.Coerce"
    , Var (Qualified (Just (ModuleName "Safe.Coerce")) (Ident "coerce")) <- peel fn
    , [ dict ] <- NEA.toArray args ->
        isPureAllocOrAtom dict
  _ -> false

isIdentityAbs :: NeutralExpr -> Boolean
isIdentityAbs e = case peel e of
  Abs params body
    | [ Tuple _ pLvl ] <- NEA.toArray params
    , Local _ bLvl <- peel body
    , bLvl == pLvl -> true
  _ -> false

isSimpleCallee :: NeutralExpr -> Boolean
isSimpleCallee e = case peel e of
  Local _ _ -> true
  Var _ -> true
  Abs params _ | NEA.length params == 1 -> true
  _ -> false

isCheapLit :: NeutralExpr -> Boolean
isCheapLit e = case peel e of
  Lit (LitInt _) -> true
  Lit (LitNumber _) -> true
  Lit (LitString _) -> true
  Lit (LitChar _) -> true
  Lit (LitBoolean _) -> true
  _ -> false

isPureCtorHead :: NeutralExpr -> Array NeutralExpr -> Boolean
isPureCtorHead h args = case peel h of
  CtorDef _ _ _ fields -> A.length fields > A.length args
  Var (Qualified (Just _) (Ident name)) -> isUpperStart name
  _ -> false

isImmediateValue :: NeutralExpr -> Boolean
isImmediateValue e = case peel e of
  Local _ _ -> true
  Var _ -> true
  Abs _ _ -> true
  UncurriedAbs _ _ -> true
  CtorDef _ _ _ _ -> true
  _ -> false
