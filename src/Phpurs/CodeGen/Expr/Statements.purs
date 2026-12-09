-- | Binding, effect and branch rules for expression translation.
module Phpurs.CodeGen.Expr.Statements
  ( translateBranch
  , translateEffectBind
  , translateEffectDefer
  , translateEffectPure
  , translateLet
  , translateLetRec
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple)
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque, isBranchOrFail)
import Phpurs.CodeGen.Expr.LetRec as LetRec
import Phpurs.CodeGen.Expr.MaybeDeforest (tryTranslateNullableMaybeLet)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , isSimpleBindingValue
  , totalUsagesOf
  , translateValue
  )
import Phpurs.CodeGen.Expr.UnconsDeforest (tryTranslateUnconsLet)
import Phpurs.CodeGen.Intrinsics.STArray (tryTranslateSTArrayEffectBind)
import Phpurs.CodeGen.Loops.EffectLoops
  ( discardEffectStmt
  , tryTranslateTailRecBind
  , tryTranslateTailRecLet
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn (Ident)
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax (Level, Pair(..))

translateLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateLet translate ctx nextId ident level val body =
  if totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf body) == 0 then
    translate ctx nextId body
  else case tryTranslateTailRecLet translate ctx nextId ident level val body of
    Just lowered -> lowered
    Nothing -> case tryTranslateUnconsLet translate ctx nextId ident level val body of
      Just lowered -> lowered
      Nothing -> case tryTranslateNullableMaybeLet translate ctx nextId ident level val body of
        Just lowered -> lowered
        Nothing -> translateDefaultLet translate ctx nextId ident level val body

translateDefaultLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateDefaultLet translate ctx nextId ident level val body =
  let
    oldVarName = localId ident level
    -- Non-tail siblings (e.g. two call arguments) keep unique names because
    -- their statements run before either result expression is consumed.
    -- The dedicated suffix also separates slots from parameters/captures.
    varName = case ident of
      Nothing
        | ctx.isTail && Array.null ctx.loops && not (Map.member oldVarName ctx.boundVars) &&
            isSimpleBindingValue val ->
            oldVarName <> "_slot"
      _ -> oldVarName <> "_" <> show nextId
    resVal = translateValue translate ctx nextId val
    nextCtx = ctx
      { boundVars = Map.insert oldVarName varName ctx.boundVars
      , nullableMaybeVars = Map.delete oldVarName ctx.nullableMaybeVars
      , scalarRecordVars = Map.delete oldVarName ctx.scalarRecordVars
      , unboxedSTArrays = Map.delete oldVarName ctx.unboxedSTArrays
      }
    resBody = translate nextCtx (resVal.nextId + 1) body
  in
    { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
    , expr: resBody.expr
    , nextId: resBody.nextId
    }

translateLetRec
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateLetRec = LetRec.translateLetRec

translateEffectBind
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateEffectBind translate ctx nextId tcoExpr ident level val body =
  case tryTranslateTailRecBind translate ctx nextId tcoExpr of
    Just lowered -> lowered
    Nothing -> case tryTranslateSTArrayEffectBind translate ctx nextId ident level val body of
      Just lowered -> lowered
      Nothing -> translateDefaultEffectBind translate ctx nextId ident level val body

translateDefaultEffectBind
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateDefaultEffectBind translate ctx nextId ident level val body =
  let
    resVal = translate ((valueContext ctx) { inEffectBlock = true }) nextId val
    valExpr = executeIfOpaque val resVal.expr
  in
    if totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf body) == 0 then
      let
        execStmt = discardEffectStmt val resVal.expr
        resBody = translate (ctx { inEffectBlock = true, inEffectTail = true }) resVal.nextId body
      in
        { stmts: resVal.stmts <> execStmt <> resBody.stmts
        , expr: effectBodyExpr body resBody
        , nextId: resBody.nextId
        }
    else
      let
        oldVarName = localId ident level
        varName = oldVarName <> "_" <> show nextId
        resBody = translate
          ( ctx
              { boundVars = Map.insert oldVarName varName ctx.boundVars
              , nullableMaybeVars = Map.delete oldVarName ctx.nullableMaybeVars
              , scalarRecordVars = Map.delete oldVarName ctx.scalarRecordVars
              , unboxedSTArrays = Map.delete oldVarName ctx.unboxedSTArrays
              , inEffectBlock = true
              , inEffectTail = true
              }
          )
          (resVal.nextId + 1)
          body
      in
        { stmts: resVal.stmts <> [ PhpAssign varName valExpr ] <> resBody.stmts
        , expr: effectBodyExpr body resBody
        , nextId: resBody.nextId
        }

effectBodyExpr :: TcoExpr -> TranslationResult -> PhpExpr
effectBodyExpr body resBody = case Array.last resBody.stmts of
  Just (PhpGoto _) -> resBody.expr
  _ -> executeIfOpaque body resBody.expr

translateEffectPure
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TranslationResult
translateEffectPure translate ctx nextId e =
  translate (valueContext ctx) nextId e

translateEffectDefer
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
translateEffectDefer translate ctx nextId tcoExpr e =
  let
    res = translate ((valueContext ctx) { inEffectBlock = true, unboxedSTArrays = Map.empty })
      nextId
      e
    useVars = closureCaptures ctx tcoExpr
  in
    { stmts: []
    , expr: PhpFunction useVars [] "" (res.stmts <> [ PhpReturn (effectBodyExpr e res) ])
    , nextId: res.nextId
    }

effectArmExpr :: TranslationContext -> TcoExpr -> TranslationResult -> PhpExpr
effectArmExpr ctx body resBody =
  if not ctx.inEffectBlock || isBranchOrFail body then resBody.expr
  else effectBodyExpr body resBody

translateBranch
  :: Translate
  -> TranslationContext
  -> Int
  -> NEA.NonEmptyArray (Pair TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateBranch translate ctx nextId pairs def =
  let
    resDef = translate ctx nextId def
    defExpr = effectArmExpr ctx def resDef
    tmpVar = "__t" <> show resDef.nextId
    labelName = "end_branch_" <> show resDef.nextId
    accPairs = foldl
      ( \acc (Pair condExpr@(TcoExpr _ _cond) bodyExpr@(TcoExpr _ _body)) ->
          let
            resCond = translateValue translate ctx acc.nextId condExpr
            resBody = translate ctx resCond.nextId bodyExpr
            armExpr = effectArmExpr ctx bodyExpr resBody
            ifNode = PhpIf resCond.expr
              (resBody.stmts <> [ PhpAssign tmpVar armExpr, PhpGoto labelName ])
              []
          in
            { stmts: acc.stmts <> resCond.stmts <> [ ifNode ], nextId: resBody.nextId }
      )
      { stmts: [], nextId: resDef.nextId + 1 }
      (toArray pairs)
    finalDef = resDef.stmts <> [ PhpAssign tmpVar defExpr, PhpLabel labelName ]
  in
    case extractMatch tmpVar accPairs.stmts finalDef of
      Just matchExpr -> { stmts: [], expr: matchExpr, nextId: accPairs.nextId }
      Nothing -> case extractComplementaryTernary tmpVar accPairs.stmts finalDef of
        Just ternExpr -> { stmts: [], expr: ternExpr, nextId: accPairs.nextId }
        Nothing ->
          { stmts: [ PhpAssign tmpVar PhpNull ] <> accPairs.stmts <> finalDef
          , expr: PhpVar tmpVar
          , nextId: accPairs.nextId
          }

-- | Collapse exhaustive two-arm complementary boolean branches (e.g. deforested
-- | `Maybe` matches `if (!$ok) { $t = a; goto L; } if ($ok) { $t = b; goto L; } throw ...`)
-- | into a single `PhpTernary`, removing branches, gotos, and unreachable throws.
extractComplementaryTernary :: String -> Array PhpExpr -> Array PhpExpr -> Maybe PhpExpr
extractComplementaryTernary tmpVar ifNodes defStmts = case ifNodes, defStmts of
  [ PhpIf c1 [ PhpAssign t1 e1, PhpGoto _ ] []
  , PhpIf c2 [ PhpAssign t2 e2, PhpGoto _ ] []
  ],
  [ PhpThrow _, PhpAssign _ _, PhpLabel _ ]
    | t1 == tmpVar && t2 == tmpVar && isSimpleComplementary c1 c2 ->
        Just (PhpTernary c1 e1 e2)
  _, _ -> Nothing

isSimpleComplementary :: PhpExpr -> PhpExpr -> Boolean
isSimpleComplementary a b = case a, b of
  PhpUnaryOp "!" (PhpVar v1), PhpVar v2 -> v1 == v2
  PhpVar v1, PhpUnaryOp "!" (PhpVar v2) -> v1 == v2
  PhpBinOp "===" (PhpVar v1) r1, PhpBinOp "!==" (PhpVar v2) r2 ->
    v1 == v2 && r1 == r2 && isTrivialCmpRhs r1
  PhpBinOp "!==" (PhpVar v1) r1, PhpBinOp "===" (PhpVar v2) r2 ->
    v1 == v2 && r1 == r2 && isTrivialCmpRhs r1
  PhpBinOp "<" (PhpVar v1) (PhpInt n1), PhpBinOp ">=" (PhpVar v2) (PhpInt n2) ->
    v1 == v2 && n1 == n2
  PhpBinOp ">=" (PhpVar v1) (PhpInt n1), PhpBinOp "<" (PhpVar v2) (PhpInt n2) ->
    v1 == v2 && n1 == n2
  _, _ -> false

isTrivialCmpRhs :: PhpExpr -> Boolean
isTrivialCmpRhs = case _ of
  PhpNull -> true
  PhpInt _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  _ -> false

extractMatch :: String -> Array PhpExpr -> Array PhpExpr -> Maybe PhpExpr
extractMatch tmpVar ifNodes defStmts = case Array.uncons ifNodes of
  Nothing -> Nothing
  Just { head: PhpIf (PhpBinOp "===" subj val) [ PhpAssign tVar body, PhpGoto _ ] [], tail }
    | tVar == tmpVar ->
        case checkMatchTail tmpVar subj tail [ { val, body } ] of
          Just validCases ->
            if Array.length defStmts == 2 then
              case Array.index defStmts 0 of
                Just (PhpAssign tVar3 defExpr) | tVar3 == tmpVar ->
                  Just (PhpMatch subj validCases defExpr)
                _ -> Nothing
            else Nothing
          Nothing -> Nothing
  _ -> Nothing

checkMatchTail
  :: String
  -> PhpExpr
  -> Array PhpExpr
  -> Array { val :: PhpExpr, body :: PhpExpr }
  -> Maybe (Array { val :: PhpExpr, body :: PhpExpr })
checkMatchTail tmpVar subj rest acc = case Array.uncons rest of
  Nothing -> Just acc
  Just
    { head: PhpIf (PhpBinOp "===" s v) [ PhpAssign tVar2 b, PhpGoto _ ] []
    , tail: t
    } | s == subj && tVar2 == tmpVar ->
    checkMatchTail tmpVar subj t (Array.snoc acc { val: v, body: b })
  _ -> Nothing
