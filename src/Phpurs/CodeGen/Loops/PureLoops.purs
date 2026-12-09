-- | Direct PHP loop lowering for pure `Control.Monad.Rec.Class` loops
-- | (`tailRec`, `monadRecIdentity.tailRecM`, `monadRecEither.tailRecM`,
-- | `monadRecMaybe.tailRecM`), with general scalar replacement for
-- | non-escaping loop-state records.
module Phpurs.CodeGen.Loops.PureLoops
  ( translatePureRecCall
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..), TcoRef(..), tcoAnalysisOf)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.FreeVars (localId)
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendSyntax(..)
  , Level
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

data PureRecKind
  = RecPure
  | RecEither
  | RecMaybe

loopClass :: String
loopClass = "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Loop"

doneClass :: String
doneClass = "\\Control\\Monad\\Rec\\Class\\Control_Monad_Rec_Class_Done"

leftClass :: String
leftClass = "\\Data\\Either\\Data_Either_Left"

rightClass :: String
rightClass = "\\Data\\Either\\Data_Either_Right"

justClass :: String
justClass = "\\Data\\Maybe\\Data_Maybe_Just"

nothingClass :: String
nothingClass = "\\Data\\Maybe\\Data_Maybe_Nothing"

nothingInstance :: PhpExpr
nothingInstance = PhpRaw (nothingClass <> "::$instance")

type PureRecCall =
  { kind :: PureRecKind
  , stepFn :: TcoExpr
  , initArg :: TcoExpr
  , extraArgs :: Array TcoExpr
  }

translatePureRecCall
  :: Translate -> TranslationContext -> Int -> TcoExpr -> Maybe TranslationResult
translatePureRecCall translate ctx nextId expr = do
  call <- matchPureRecCall expr
  let
    lowered = case matchSingleArgAbs call.stepFn of
      Just absInfo ->
        lowerInlinePureRec translate ctx nextId call.kind absInfo call.initArg
      Nothing ->
        lowerDynamicPureRec translate ctx nextId call.kind call.stepFn call.initArg
  pure (applyExtraArgs translate ctx lowered call.extraArgs)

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

matchPureRecCall :: TcoExpr -> Maybe PureRecCall
matchPureRecCall expr =
  let
    Tuple head args = flattenAnyCall expr
  in
    case peelTco head of
      Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "tailRec")) ->
        case Array.uncons args of
          Just { head: stepFn, tail: rest1 } ->
            case Array.uncons rest1 of
              Just { head: initArg, tail: extraArgs } ->
                Just { kind: RecPure, stepFn, initArg, extraArgs }
              Nothing -> Nothing
          Nothing -> Nothing
      Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "tailRecM")) ->
        case Array.uncons args of
          Just { head: dict, tail: rest0 } -> do
            kind <- matchPureMonadRecDict dict
            case Array.uncons rest0 of
              Just { head: stepFn, tail: rest1 } ->
                case Array.uncons rest1 of
                  Just { head: initArg, tail: extraArgs } ->
                    Just { kind, stepFn, initArg, extraArgs }
                  Nothing -> Nothing
              Nothing -> Nothing
          Nothing -> Nothing
      Accessor dict (GetProp "tailRecM") -> do
        kind <- matchPureMonadRecDict dict
        case Array.uncons args of
          Just { head: stepFn, tail: rest1 } ->
            case Array.uncons rest1 of
              Just { head: initArg, tail: extraArgs } ->
                Just { kind, stepFn, initArg, extraArgs }
              Nothing -> Nothing
          Nothing -> Nothing
      _ -> Nothing

matchPureMonadRecDict :: TcoExpr -> Maybe PureRecKind
matchPureMonadRecDict expr = case peelTco expr of
  Var (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident name)) ->
    case name of
      "monadRecIdentity" -> Just RecPure
      "monadRecEither" -> Just RecEither
      "monadRecMaybe" -> Just RecMaybe
      _ -> Nothing
  _ -> Nothing

--------------------------------------------------------------------------------
-- Inline step function lowering + optional loop-state record scalar replacement
--------------------------------------------------------------------------------

data LoopState
  = BoxedParam String
  | ScalarRecord (Array { key :: String, var :: String }) (Map String String)

lowerInlinePureRec
  :: Translate
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> { paramId :: Maybe Ident, paramLvl :: Level, body :: TcoExpr }
  -> TcoExpr
  -> TranslationResult
lowerInlinePureRec translate ctx nextId kind { paramId, paramLvl, body } initArg =
  let
    loopLabel = "tco_pure_loop_" <> show nextId
    doneLabel = "tco_pure_done_" <> show nextId
    resVar = "__prec_res_" <> show nextId
    oldParam = localId paramId paramLvl
    mbScalarKeys = findScalarRecordKeys kind paramLvl body
  in
    case mbScalarKeys of
      Just keys ->
        let
          baseId = nextId + 1
          fields = Array.mapWithIndex
            (\idx key -> { key, var: "__sr_" <> show baseId <> "_" <> show idx })
            keys
          fieldMap = foldl (\m f -> Map.insert f.key f.var m) Map.empty fields
          initId = baseId + Array.length fields
          initRes = emitScalarInit translate ctx initId fields fieldMap initArg
          stepCtx = (valueContext ctx)
            { boundVars = Map.delete oldParam ctx.boundVars
            , scalarRecordVars = Map.insert oldParam fieldMap ctx.scalarRecordVars
            }
          stepRes = translatePureRecStep translate stepCtx kind (ScalarRecord fields fieldMap)
            loopLabel
            resVar
            doneLabel
            initRes.nextId
            body
        in
          { stmts:
              initRes.stmts
                <> [ PhpAssign resVar PhpNull, PhpLabel loopLabel ]
                <> stepRes.stmts
                <> [ PhpLabel doneLabel ]
          , expr: PhpVar resVar
          , nextId: stepRes.nextId
          }
      Nothing ->
        let
          resInit = translateValue translate ctx (nextId + 1) initArg
          paramVar = oldParam <> "_" <> show resInit.nextId
          stepCtx = (valueContext ctx)
            { boundVars = Map.insert oldParam paramVar ctx.boundVars
            , scalarRecordVars = Map.delete oldParam ctx.scalarRecordVars
            }
          stepRes = translatePureRecStep translate stepCtx kind (BoxedParam paramVar)
            loopLabel
            resVar
            doneLabel
            (resInit.nextId + 1)
            body
        in
          { stmts:
              resInit.stmts
                <> [ PhpAssign paramVar resInit.expr, PhpAssign resVar PhpNull, PhpLabel loopLabel ]
                <> stepRes.stmts
                <> [ PhpLabel doneLabel ]
          , expr: PhpVar resVar
          , nextId: stepRes.nextId
          }

-- | Initialize scalarized loop-state variables directly from a record literal
-- | when possible (zero allocation), or by unpacking an arbitrary record value
-- | once before loop entry.
emitScalarInit
  :: Translate
  -> TranslationContext
  -> Int
  -> Array { key :: String, var :: String }
  -> Map String String
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitScalarInit translate ctx nextId fields fieldMap initArg =
  case matchRecordProps initArg of
    Just props | propsMatchKeys props fieldMap ->
      foldl
        ( \acc (Prop k v) ->
            let
              resV = translateValue translate ctx acc.nextId v
              targetVar = fromMaybe "" (Map.lookup k fieldMap)
            in
              { stmts: acc.stmts <> resV.stmts <> [ PhpAssign targetVar resV.expr ]
              , nextId: resV.nextId
              }
        )
        { stmts: [], nextId }
        props
    _ ->
      let
        resInit = translateValue translate ctx nextId initArg
        initVar = "__sr_init_" <> show resInit.nextId
        unpackStmts = map
          (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar initVar) f.key))
          fields
      in
        { stmts: resInit.stmts <> [ PhpAssign initVar resInit.expr ] <> unpackStmts
        , nextId: resInit.nextId + 1
        }

-- | Emit parallel loop-state update and jump to `loopLabel`.
emitLoopJump
  :: Translate
  -> TranslationContext
  -> LoopState
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitLoopJump translate ctx loopState loopLabel nextId nextArg = case loopState of
  BoxedParam paramVar ->
    let
      res = translateValue translate ctx nextId nextArg
    in
      { stmts: res.stmts <> [ PhpAssign paramVar res.expr, PhpGoto loopLabel ]
      , nextId: res.nextId
      }
  ScalarRecord fields fieldMap ->
    case matchRecordProps nextArg of
      Just props | propsMatchKeys props fieldMap ->
        let
          evaluated = foldl
            ( \acc (Prop k v) ->
                let
                  resV = translateValue translate ctx acc.nextId v
                  tmpVar = "__sr_next_" <> show resV.nextId
                  targetVar = fromMaybe "" (Map.lookup k fieldMap)
                in
                  { stmts: acc.stmts <> resV.stmts <> [ PhpAssign tmpVar resV.expr ]
                  , commits: Array.snoc acc.commits (PhpAssign targetVar (PhpVar tmpVar))
                  , nextId: resV.nextId + 1
                  }
            )
            { stmts: [], commits: [], nextId }
            props
        in
          { stmts: evaluated.stmts <> evaluated.commits <> [ PhpGoto loopLabel ]
          , nextId: evaluated.nextId
          }
      _ ->
        let
          res = translateValue translate ctx nextId nextArg
          dynVar = "__sr_dyn_" <> show res.nextId
          unpackStmts = map
            (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar dynVar) f.key))
            fields
        in
          { stmts:
              res.stmts
                <> [ PhpAssign dynVar res.expr ]
                <> unpackStmts
                <> [ PhpGoto loopLabel ]
          , nextId: res.nextId + 1
          }

emitLoopJumpExpr
  :: LoopState -> String -> Int -> PhpExpr -> { stmts :: Array PhpExpr, nextId :: Int }
emitLoopJumpExpr loopState loopLabel nextId payloadExpr = case loopState of
  BoxedParam paramVar ->
    { stmts: [ PhpAssign paramVar payloadExpr, PhpGoto loopLabel ]
    , nextId
    }
  ScalarRecord fields _ ->
    let
      dynVar = "__sr_dyn_" <> show nextId
      unpackStmts = map
        (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar dynVar) f.key))
        fields
    in
      { stmts: [ PhpAssign dynVar payloadExpr ] <> unpackStmts <> [ PhpGoto loopLabel ]
      , nextId: nextId + 1
      }

translatePureRecStep
  :: Translate
  -> TranslationContext
  -> PureRecKind
  -> LoopState
  -> String
  -> String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
translatePureRecStep translate ctx kind loopState loopLabel resVar doneLabel nextId expr =
  case peelTco expr of
    Let ident lvl val body ->
      if totalUsagesOf (TcoLocal ident lvl) (tcoAnalysisOf body) == 0 then
        translatePureRecStep translate ctx kind loopState loopLabel resVar doneLabel nextId body
      else
        let
          oldName = localId ident lvl
          varName = oldName <> "_" <> show nextId
          resVal = translateValue translate ctx nextId val
          newCtx = ctx
            { boundVars = Map.insert oldName varName ctx.boundVars
            , scalarRecordVars = Map.delete oldName ctx.scalarRecordVars
            }
          resBody = translatePureRecStep translate newCtx kind loopState loopLabel resVar doneLabel
            (resVal.nextId + 1)
            body
        in
          { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
          , nextId: resBody.nextId
          }

    Branch pairs def ->
      let
        acc = foldl
          ( \a (Pair condExpr branchBody) ->
              let
                resCond = translateValue translate ctx a.nextId condExpr
                resB = translatePureRecStep translate ctx kind loopState loopLabel resVar doneLabel
                  resCond.nextId
                  branchBody
              in
                { stmts: a.stmts <> resCond.stmts <> [ PhpIf resCond.expr resB.stmts [] ]
                , nextId: resB.nextId
                }
          )
          { stmts: [], nextId }
          (NEA.toArray pairs)
        resDef = translatePureRecStep translate ctx kind loopState loopLabel resVar doneLabel
          acc.nextId
          def
      in
        { stmts: acc.stmts <> resDef.stmts, nextId: resDef.nextId }

    Fail msg ->
      { stmts: [ PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__")) ]
      , nextId
      }

    _ ->
      emitLeaf expr
  where
  wrapDone :: PhpExpr -> PhpExpr
  wrapDone v = case kind of
    RecPure -> v
    RecEither -> PhpNew rightClass [ v ]
    RecMaybe -> PhpNew justClass [ v ]

  emitStepInner inner = case peelTco inner of
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
      [ Tuple _ nextArg ] ->
      emitLoopJump translate ctx loopState loopLabel nextId nextArg
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Done")) _ _ _
      [ Tuple _ doneVal ] ->
      let
        res = translateValue translate ctx nextId doneVal
      in
        { stmts: res.stmts <> [ PhpAssign resVar (wrapDone res.expr), PhpGoto doneLabel ]
        , nextId: res.nextId
        }
    _ ->
      let
        res = translateValue translate ctx nextId inner
      in
        emitDynamicStepDispatch res.stmts res.expr res.nextId

  emitLeaf val = case kind of
    RecPure ->
      emitStepInner val
    RecEither -> case peelTco val of
      CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
        [ Tuple _ inner ] ->
        emitStepInner inner
      CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Left")) _ _ _
        [ Tuple _ errVal ] ->
        let
          res = translateValue translate ctx nextId errVal
        in
          { stmts: res.stmts <>
              [ PhpAssign resVar (PhpNew leftClass [ res.expr ]), PhpGoto doneLabel ]
          , nextId: res.nextId
          }
      _ ->
        let
          res = translateValue translate ctx nextId val
          tmp = "__prec_dyn_" <> show res.nextId
          innerVal = PhpPropertyAccess (PhpVar tmp) "value0"
          jumpRes = emitLoopJumpExpr loopState loopLabel (res.nextId + 1)
            (PhpPropertyAccess innerVal "value0")
        in
          { stmts:
              res.stmts <>
                [ PhpAssign tmp res.expr
                , PhpIf (PhpInstanceOf (PhpVar tmp) leftClass)
                    [ PhpAssign resVar (PhpVar tmp), PhpGoto doneLabel ]
                    []
                , PhpIf (PhpInstanceOf (PhpVar tmp) rightClass)
                    [ PhpIf (PhpInstanceOf innerVal loopClass)
                        jumpRes.stmts
                        []
                    , PhpIf (PhpInstanceOf innerVal doneClass)
                        [ PhpAssign resVar
                            (PhpNew rightClass [ PhpPropertyAccess innerVal "value0" ])
                        , PhpGoto doneLabel
                        ]
                        []
                    ]
                    []
                , PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__")
                ]
          , nextId: jumpRes.nextId
          }
    RecMaybe -> case peelTco val of
      CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
        [ Tuple _ inner ] ->
        emitStepInner inner
      CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] ->
        { stmts: [ PhpAssign resVar (nothingInstance), PhpGoto doneLabel ]
        , nextId
        }
      _ ->
        let
          res = translateValue translate ctx nextId val
          tmp = "__prec_dyn_" <> show res.nextId
          innerVal = PhpPropertyAccess (PhpVar tmp) "value0"
          jumpRes = emitLoopJumpExpr loopState loopLabel (res.nextId + 1)
            (PhpPropertyAccess innerVal "value0")
        in
          { stmts:
              res.stmts <>
                [ PhpAssign tmp res.expr
                , PhpIf (PhpInstanceOf (PhpVar tmp) nothingClass)
                    [ PhpAssign resVar (nothingInstance), PhpGoto doneLabel ]
                    []
                , PhpIf (PhpInstanceOf (PhpVar tmp) justClass)
                    [ PhpIf (PhpInstanceOf innerVal loopClass)
                        jumpRes.stmts
                        []
                    , PhpIf (PhpInstanceOf innerVal doneClass)
                        [ PhpAssign resVar
                            (PhpNew justClass [ PhpPropertyAccess innerVal "value0" ])
                        , PhpGoto doneLabel
                        ]
                        []
                    ]
                    []
                , PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__")
                ]
          , nextId: jumpRes.nextId
          }

  emitDynamicStepDispatch preStmts stepExpr nid =
    let
      tmp = "__prec_step_" <> show nid
      jumpRes = emitLoopJumpExpr loopState loopLabel (nid + 1)
        (PhpPropertyAccess (PhpVar tmp) "value0")
    in
      { stmts:
          preStmts <>
            [ PhpAssign tmp stepExpr
            , PhpIf (PhpInstanceOf (PhpVar tmp) loopClass)
                jumpRes.stmts
                []
            , PhpIf (PhpInstanceOf (PhpVar tmp) doneClass)
                [ PhpAssign resVar (wrapDone (PhpPropertyAccess (PhpVar tmp) "value0"))
                , PhpGoto doneLabel
                ]
                []
            , PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__")
            ]
      , nextId: jumpRes.nextId
      }

--------------------------------------------------------------------------------
-- Non-inline step function lowering (flat while loop, zero wrapper closures)
--------------------------------------------------------------------------------

lowerDynamicPureRec
  :: Translate
  -> TranslationContext
  -> Int
  -> PureRecKind
  -> TcoExpr
  -> TcoExpr
  -> TranslationResult
lowerDynamicPureRec translate ctx nextId kind stepFn initArg =
  let
    resFn = translateValue translate ctx nextId stepFn
    resInit = translateValue translate ctx resFn.nextId initArg
    baseId = resInit.nextId
    stepVar = "__prec_step_" <> show baseId
    resVar = "__prec_res_" <> show baseId
    fnNeedBind = case resFn.expr of
      PhpVar _ -> false
      PhpGlobalVar _ _ -> false
      _ -> true
    fnVarName = "__prec_fn_" <> show baseId
    fnBindStmts = if fnNeedBind then [ PhpAssign fnVarName resFn.expr ] else []
    fnExpr = if fnNeedBind then PhpVar fnVarName else resFn.expr
    initCall = PhpCall fnExpr [ resInit.expr ]
    loopStmts = case kind of
      RecPure ->
        [ PhpAssign stepVar initCall
        , PhpWhile (PhpInstanceOf (PhpVar stepVar) loopClass)
            [ PhpAssign stepVar (PhpCall fnExpr [ PhpPropertyAccess (PhpVar stepVar) "value0" ]) ]
        , PhpIf (PhpUnaryOp "!" (PhpInstanceOf (PhpVar stepVar) doneClass))
            [ PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__") ]
            []
        , PhpAssign resVar (PhpPropertyAccess (PhpVar stepVar) "value0")
        ]
      RecEither ->
        let
          inner = PhpPropertyAccess (PhpVar stepVar) "value0"
          isLoop = PhpBinOp "&&"
            (PhpInstanceOf (PhpVar stepVar) rightClass)
            (PhpInstanceOf inner loopClass)
          isDone = PhpBinOp "&&"
            (PhpInstanceOf (PhpVar stepVar) rightClass)
            (PhpInstanceOf inner doneClass)
        in
          [ PhpAssign stepVar initCall
          , PhpWhile isLoop
              [ PhpAssign stepVar (PhpCall fnExpr [ PhpPropertyAccess inner "value0" ]) ]
          , PhpIf (PhpInstanceOf (PhpVar stepVar) leftClass)
              [ PhpAssign resVar (PhpVar stepVar) ]
              [ PhpIf isDone
                  [ PhpAssign resVar (PhpNew rightClass [ PhpPropertyAccess inner "value0" ]) ]
                  [ PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__") ]
              ]
          ]
      RecMaybe ->
        let
          inner = PhpPropertyAccess (PhpVar stepVar) "value0"
          isLoop = PhpBinOp "&&"
            (PhpInstanceOf (PhpVar stepVar) justClass)
            (PhpInstanceOf inner loopClass)
          isDone = PhpBinOp "&&"
            (PhpInstanceOf (PhpVar stepVar) justClass)
            (PhpInstanceOf inner doneClass)
        in
          [ PhpAssign stepVar initCall
          , PhpWhile isLoop
              [ PhpAssign stepVar (PhpCall fnExpr [ PhpPropertyAccess inner "value0" ]) ]
          , PhpIf (PhpInstanceOf (PhpVar stepVar) nothingClass)
              [ PhpAssign resVar (nothingInstance) ]
              [ PhpIf isDone
                  [ PhpAssign resVar (PhpNew justClass [ PhpPropertyAccess inner "value0" ]) ]
                  [ PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__") ]
              ]
          ]
  in
    { stmts: resFn.stmts <> fnBindStmts <> resInit.stmts <> loopStmts
    , expr: PhpVar resVar
    , nextId: baseId + 1
    }

--------------------------------------------------------------------------------
-- Scalar record analysis (strictly sound, general)
--------------------------------------------------------------------------------

findScalarRecordKeys :: PureRecKind -> Level -> TcoExpr -> Maybe (Array String)
findScalarRecordKeys kind paramLvl body = do
  accessedProps <- collectParamProps paramLvl body
  let payloads = collectLoopPayloads kind body
  first <- Array.head payloads
  firstKeys <- recordKeySet first
  if Set.isEmpty firstKeys then Nothing
  else if
    all (\p -> recordKeySet p == Just firstKeys) payloads
      && all (\k -> Set.member k firstKeys) accessedProps then
    Just (Array.fromFoldable firstKeys)
  else
    Nothing

recordKeySet :: TcoExpr -> Maybe (Set String)
recordKeySet expr = do
  props <- matchRecordProps expr
  let keys = map (\(Prop k _) -> k) props
  let keySet = Set.fromFoldable keys
  if Set.size keySet == Array.length props then Just keySet else Nothing

matchRecordProps :: TcoExpr -> Maybe (Array (Prop TcoExpr))
matchRecordProps expr = case peelTco expr of
  Lit (LitRecord props) -> Just props
  _ -> Nothing

propsMatchKeys :: Array (Prop TcoExpr) -> Map String String -> Boolean
propsMatchKeys props fieldMap =
  Array.length props == Map.size fieldMap
    && all (\(Prop k _) -> Map.member k fieldMap) props
    && Set.size (Set.fromFoldable (map (\(Prop k _) -> k) props)) == Array.length props

-- | Collect all properties accessed on `paramLvl`. Returns `Nothing` if
-- | `paramLvl` escapes anywhere (used outside `GetProp`, or captured inside a
-- | nested closure / effect thunk / recursive binding).
collectParamProps :: Level -> TcoExpr -> Maybe (Set String)
collectParamProps target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> collectParamProps target inner
  Syn.TypeApp inner _ -> collectParamProps target inner
  Accessor base (GetProp prop) | isLocalTco target base ->
    Just (Set.singleton prop)
  Local _ l | l == target ->
    Nothing
  Let _ l val body -> do
    s1 <- collectParamProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectParamProps target body
  EffectBind _ l val body -> do
    s1 <- collectParamProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectParamProps target body
  Abs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedAbs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedEffectAbs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  EffectDefer _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  LetRec _ _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  other ->
    foldl
      (\mbAcc child -> Set.union <$> mbAcc <*> collectParamProps target child)
      (Just Set.empty)
      other

collectLoopPayloads :: PureRecKind -> TcoExpr -> Array TcoExpr
collectLoopPayloads kind expr = case peelTco expr of
  Let _ _ _ body -> collectLoopPayloads kind body
  Branch pairs def ->
    Array.concatMap (\(Pair _ b) -> collectLoopPayloads kind b) (NEA.toArray pairs)
      <> collectLoopPayloads kind def
  Fail _ -> []
  other -> case kind, other of
    RecPure,
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
      [ Tuple _ arg ] ->
      [ arg ]
    RecEither,
    CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
      [ Tuple _ inner ] ->
      case peelTco inner of
        CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
          [ Tuple _ arg ] ->
          [ arg ]
        _ -> []
    RecMaybe,
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
      [ Tuple _ inner ] ->
      case peelTco inner of
        CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
          [ Tuple _ arg ] ->
          [ arg ]
        _ -> []
    _, _ -> []

--------------------------------------------------------------------------------
-- AST Helpers
--------------------------------------------------------------------------------

peelTco :: TcoExpr -> BackendSyntax TcoExpr
peelTco (TcoExpr _ syntax) = case syntax of
  Typed _ inner -> peelTco inner
  Syn.TypeApp inner _ -> peelTco inner
  other -> other

flattenAnyCall :: TcoExpr -> Tuple TcoExpr (Array TcoExpr)
flattenAnyCall expr = case peelTco expr of
  App fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> NEA.toArray args)
  UncurriedApp fn args ->
    let
      Tuple innerFn innerArgs = flattenAnyCall fn
    in
      Tuple innerFn (innerArgs <> args)
  _ -> Tuple expr []

matchSingleArgAbs :: TcoExpr -> Maybe { paramId :: Maybe Ident, paramLvl :: Level, body :: TcoExpr }
matchSingleArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple paramId paramLvl ] -> Just { paramId, paramLvl, body }
    _ -> Nothing
  UncurriedAbs [ Tuple paramId paramLvl ] body -> Just { paramId, paramLvl, body }
  _ -> Nothing

isLocalTco :: Level -> TcoExpr -> Boolean
isLocalTco target expr = case peelTco expr of
  Local _ l -> l == target
  _ -> false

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
