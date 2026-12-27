-- | Shared AST helpers, runtime class names, loop-variable shadowing helpers,
-- | ADT matchers, and pure step-body walkers for `ArrayLoops`, `EffectLoops`,
-- | and `PureLoops`.
module Phpurs.CodeGen.Loops.Common
  ( module TcoHelpersReexport
  , LetFrame
  , LetOneArgAbs
  , OneArgAbs
  , StepOut
  , TwoArgAbs
  , applyExtraArgs
  , bindCalleeIfComplex
  , bindLoopVar
  , bindLoopVars
  , bindScalarLoopVar
  , countTcoLevel
  , decStmt
  , doneClass
  , incStmt
  , isCtor0
  , isCtor1
  , isCtor2
  , isCtorField0
  , isCtorTag
  , isLocalTco
  , isQualified
  , loopClass
  , matchLetOneArgAbs
  , matchOneArgAbs
  , matchTwoArgAbs
  , peelTco
  , pushStmt
  , translateLetFrames
  , translatePureStep
  , translatePureStepWith
  , translateStepBranch
  , translateStepLet
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context
  ( TranslationContext
  , TranslationResult
  , bindLocalVar
  , bindLocalVars
  , shadowLocalVar
  )
import Phpurs.CodeGen.Expr.Support (Translate, totalUsagesOf, translateValue, translateValues)
import Phpurs.CodeGen.TcoHelpers
  ( failMsgStmt
  , failedPatternMatchStmt
  , flattenAnyCall
  , justClass
  , leftClass
  , nothingClass
  , nothingInstance
  , rightClass
  , tupleClass
  ) as TcoHelpersReexport
import Phpurs.CodeGen.TcoHelpers (failMsgStmt, flattenAnyCall, peelType, qualifyCtorName)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )

type OneArgAbs =
  { pId :: Maybe Ident
  , pLvl :: Level
  , body :: TcoExpr
  }

type LetFrame =
  { ident :: Maybe Ident
  , level :: Level
  , val :: TcoExpr
  }

type LetOneArgAbs =
  { lets :: Array LetFrame
  , abs :: OneArgAbs
  }

type TwoArgAbs =
  { p1Id :: Maybe Ident
  , p1Lvl :: Level
  , p2Id :: Maybe Ident
  , p2Lvl :: Level
  , body :: TcoExpr
  }

type StepOut = { stmts :: Array PhpExpr, nextId :: Int }

loopClass :: String
loopClass = qualifyCtorName "Control.Monad.Rec.Class" "Loop"

doneClass :: String
doneClass = qualifyCtorName "Control.Monad.Rec.Class" "Done"

-- | Emit `$outVar[] = $valExpr;` (in-place PHP array push).
pushStmt :: String -> PhpExpr -> PhpExpr
pushStmt outVar valExpr = PhpAssignExpr (PhpRaw ("$" <> outVar <> "[]")) valExpr

-- | Emit `$idxVar = $idxVar + 1;`.
incStmt :: String -> PhpExpr
incStmt idxVar = PhpAssign idxVar (PhpBinOp "+" (PhpVar idxVar) (PhpInt 1))

-- | Emit `$idxVar = $idxVar - 1;`.
decStmt :: String -> PhpExpr
decStmt idxVar = PhpAssign idxVar (PhpBinOp "-" (PhpVar idxVar) (PhpInt 1))

-- | Bind a loop-scoped local variable and clear any outer deforested
-- | representation (`scalarRecordVars`, `.value0`, `unboxedMaybeVars`,
-- | `unboxedSTArrays`).
bindLoopVar :: String -> String -> TranslationContext -> TranslationContext
bindLoopVar = bindLocalVar

-- | Bind several loop-scoped local variables with full deforested-map shadowing.
bindLoopVars :: Array (Tuple String String) -> TranslationContext -> TranslationContext
bindLoopVars = bindLocalVars

-- | Bind a loop parameter to a scalarized property map, clearing any prior
-- | `boundVars` rename and all deforested representations for that key.
bindScalarLoopVar :: String -> Map String String -> TranslationContext -> TranslationContext
bindScalarLoopVar oldKey fieldMap ctx =
  let
    shadowed = shadowLocalVar oldKey ctx
  in
    shadowed
      { boundVars = Map.delete oldKey shadowed.boundVars
      , scalarRecordVars = Map.insert oldKey fieldMap shadowed.scalarRecordVars
      }

-- | Bind a callee expression to a local temporary unless it is already a
-- | direct `PhpVar` or `PhpGlobalVar` reference.
bindCalleeIfComplex
  :: String -> PhpExpr -> { stmts :: Array PhpExpr, expr :: PhpExpr, captureVar :: Maybe String }
bindCalleeIfComplex varName expr = case expr of
  PhpVar v -> { stmts: [], expr, captureVar: Just v }
  PhpGlobalVar _ _ -> { stmts: [], expr, captureVar: Nothing }
  _ -> { stmts: [ PhpAssign varName expr ], expr: PhpVar varName, captureVar: Just varName }

-- | Apply any trailing over-applied arguments to an already lowered loop result.
applyExtraArgs
  :: Translate -> TranslationContext -> TranslationResult -> Array TcoExpr -> TranslationResult
applyExtraArgs translate ctx res extraArgs
  | Array.null extraArgs = res
  | otherwise =
      let
        resExtra = translateValues translate ctx res.nextId extraArgs
      in
        { stmts: res.stmts <> resExtra.stmts
        , expr: foldl (\acc a -> PhpCall acc [ a ]) res.expr resExtra.exprs
        , nextId: resExtra.nextId
        }

-- | Strip outer `Typed` and `TypeApp` wrappers and return the inner syntax node.
peelTco :: TcoExpr -> BackendSyntax TcoExpr
peelTco expr = case peelType expr of
  TcoExpr _ syntax -> syntax

-- | Match a 1-argument curried or uncurried abstraction, optionally wrapped in
-- | leading `Let` frames (e.g. loop-invariant bindings hoisted before `\s -> ...`).
matchLetOneArgAbs :: TcoExpr -> Maybe LetOneArgAbs
matchLetOneArgAbs = go []
  where
  go acc expr = case matchOneArgAbs expr of
    Just absInfo -> Just { lets: acc, abs: absInfo }
    Nothing -> case peelTco expr of
      Let ident level val body ->
        go (Array.snoc acc { ident, level, val }) body
      _ -> Nothing

-- | Translate leading `Let` frames sequentially into statements and an updated
-- | context for the wrapped loop body, leaving the caller's original context
-- | untouched for evaluating sibling arguments (such as `initArg`).
translateLetFrames
  :: Translate
  -> TranslationContext
  -> Int
  -> Array LetFrame
  -> { stmts :: Array PhpExpr, ctx :: TranslationContext, nextId :: Int }
translateLetFrames translate ctx0 nextId0 = foldl step { stmts: [], ctx: ctx0, nextId: nextId0 }
  where
  step acc frame =
    let
      resVal = translateValue translate acc.ctx acc.nextId frame.val
      oldKey = localId frame.ident frame.level
      varName = oldKey <> "_" <> show resVal.nextId
      nextCtx = bindLoopVar oldKey varName acc.ctx
    in
      { stmts: acc.stmts <> resVal.stmts <> [ PhpAssign varName resVal.expr ]
      , ctx: nextCtx
      , nextId: resVal.nextId + 1
      }

-- | Match a 1-argument curried or uncurried abstraction.
matchOneArgAbs :: TcoExpr -> Maybe OneArgAbs
matchOneArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple pId pLvl ] -> Just { pId, pLvl, body }
    _ -> Nothing
  UncurriedAbs [ Tuple pId pLvl ] body -> Just { pId, pLvl, body }
  _ -> Nothing

-- | Match a 2-argument curried (flat or nested) or uncurried abstraction.
matchTwoArgAbs :: TcoExpr -> Maybe TwoArgAbs
matchTwoArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] -> Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
    [ Tuple p1Id p1Lvl ] -> case matchOneArgAbs body of
      Just { pId: p2Id, pLvl: p2Lvl, body: inner } ->
        Just { p1Id, p1Lvl, p2Id, p2Lvl, body: inner }
      Nothing -> Nothing
    _ -> Nothing
  UncurriedAbs [ Tuple p1Id p1Lvl, Tuple p2Id p2Lvl ] body ->
    Just { p1Id, p1Lvl, p2Id, p2Lvl, body }
  _ -> Nothing

-- | Test whether an expression is a reference to local variable `target`.
isLocalTco :: Level -> TcoExpr -> Boolean
isLocalTco target expr = case peelTco expr of
  Local _ l -> l == target
  _ -> false

-- | Test whether an expression is a qualified global reference `modName.ident`.
isQualified :: String -> String -> TcoExpr -> Boolean
isQualified modName ident expr = case peelTco expr of
  Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == ident
  _ -> false

-- | Match a nullary constructor either as `CtorSaturated []` or bare `Var`.
isCtor0 :: String -> String -> TcoExpr -> Boolean
isCtor0 modName ctorName expr = case peelTco expr of
  CtorSaturated (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ [] ->
    m == modName && n == ctorName
  _ -> isQualified modName ctorName expr

-- | Match a 1-argument constructor application (`CtorSaturated` or curried call).
isCtor1 :: String -> String -> TcoExpr -> Maybe TcoExpr
isCtor1 modName ctorName expr = case peelTco expr of
  CtorSaturated (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ [ Tuple _ v ]
    | m == modName && n == ctorName -> Just v
  _ -> case flattenAnyCall expr of
    Tuple head [ v ] | isQualified modName ctorName head -> Just v
    _ -> Nothing

-- | Match a 2-argument constructor application (`CtorSaturated` or curried call).
isCtor2 :: String -> String -> TcoExpr -> Maybe { fst :: TcoExpr, snd :: TcoExpr }
isCtor2 modName ctorName expr = case peelTco expr of
  CtorSaturated (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ [ Tuple _ a, Tuple _ b ]
    | m == modName && n == ctorName -> Just { fst: a, snd: b }
  _ -> case flattenAnyCall expr of
    Tuple head [ a, b ] | isQualified modName ctorName head -> Just { fst: a, snd: b }
    _ -> Nothing

-- | Match an `OpIsTag` test on local `targetLvl` for constructor `modName.ctorName`.
isCtorTag :: String -> String -> Level -> TcoExpr -> Boolean
isCtorTag modName ctorName targetLvl expr = case peelTco expr of
  PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName m)) (Ident n))) arg) ->
    m == modName && n == ctorName && isLocalTco targetLvl arg
  _ -> false

-- | Match field 0 projection (`GetCtorField ... 0`) on local `targetLvl` for
-- | constructor `modName.ctorName`.
isCtorField0 :: String -> String -> Level -> TcoExpr -> Boolean
isCtorField0 modName ctorName targetLvl expr = case peelTco expr of
  Accessor arg (GetCtorField (Qualified (Just (ModuleName m)) (Ident n)) _ _ _ _ 0) ->
    m == modName && n == ctorName && isLocalTco targetLvl arg
  _ -> false

-- | Count free occurrences of local variable `target` inside a TCO expression.
countTcoLevel :: Level -> TcoExpr -> Int
countTcoLevel target (TcoExpr _ syntax) = case syntax of
  Local _ l -> if l == target then 1 else 0
  Let _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  EffectBind _ l val body ->
    countTcoLevel target val + (if l == target then 0 else countTcoLevel target body)
  Abs params body ->
    if Array.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then 0
    else countTcoLevel target body
  UncurriedAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  UncurriedEffectAbs params body ->
    if Array.any (\(Tuple _ l) -> l == target) params then 0 else countTcoLevel target body
  LetRec l binds body ->
    if l == target then 0
    else foldl (\acc (Tuple _ v) -> acc + countTcoLevel target v) 0 (NEA.toArray binds)
      + countTcoLevel target body
  other -> foldl (\acc child -> acc + countTcoLevel target child) 0 other

-- | Translate a pure `Let` step binding with dead-binding elimination, full
-- | deforested-map shadowing, and collision-free `nextId` allocation (`val`
-- | translated first so the bound var uses `resVal.nextId`).
translateStepLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> (TranslationContext -> Int -> TcoExpr -> StepOut)
  -> StepOut
translateStepLet translate ctx nextId ident lvl val body recurse =
  if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
    recurse ctx nextId body
  else
    let
      resVal = translateValue translate ctx nextId val
      oldName = localId ident lvl
      varName = oldName <> "_" <> show resVal.nextId
      newCtx = bindLoopVar oldName varName ctx
      resBody = recurse newCtx (resVal.nextId + 1) body
    in
      { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
      , nextId: resBody.nextId
      }

-- | Translate a `Branch` step by lowering each guard and delegating arms and
-- | default to `recurse`, appending `armSuffix` to each non-default arm.
translateStepBranch
  :: Translate
  -> TranslationContext
  -> Array PhpExpr
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> (TranslationContext -> Int -> TcoExpr -> StepOut)
  -> StepOut
translateStepBranch translate ctx armSuffix nextId pairs def recurse =
  let
    acc = foldl
      ( \a (Pair condExpr branchBody) ->
          let
            resCond = translateValue translate ctx a.nextId condExpr
            resB = recurse ctx resCond.nextId branchBody
          in
            { stmts: a.stmts <> resCond.stmts
                <> [ PhpIf resCond.expr (resB.stmts <> armSuffix) [] ]
            , nextId: resB.nextId
            }
      )
      { stmts: [], nextId }
      (NEA.toArray pairs)
    resDef = recurse ctx acc.nextId def
  in
    { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

-- | Walk a pure `Let`/`Branch`/`Fail` step tree, delegating leaves to
-- | `emitLeaf` and appending `armSuffix` to each non-default branch arm.
translatePureStepWith
  :: Translate
  -> TranslationContext
  -> Array PhpExpr
  -> Int
  -> (TranslationContext -> Int -> TcoExpr -> StepOut)
  -> TcoExpr
  -> StepOut
translatePureStepWith translate ctx armSuffix nextId emitLeaf expr = case peelTco expr of
  Let ident lvl val body ->
    translateStepLet translate ctx nextId ident lvl val body recurse
  Branch pairs def ->
    translateStepBranch translate ctx armSuffix nextId pairs def recurse
  Fail msg ->
    { stmts: [ failMsgStmt msg ], nextId }
  _ ->
    emitLeaf ctx nextId expr
  where
  recurse c nid e = translatePureStepWith translate c armSuffix nid emitLeaf e

-- | Walk a pure `Let`/`Branch`/`Fail` step tree where each leaf emits its own
-- | control-flow transfer (`goto`), so branch arms need no trailing suffix.
translatePureStep
  :: Translate
  -> TranslationContext
  -> Int
  -> (TranslationContext -> Int -> TcoExpr -> StepOut)
  -> TcoExpr
  -> StepOut
translatePureStep translate ctx = translatePureStepWith translate ctx []
