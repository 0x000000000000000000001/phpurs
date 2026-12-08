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
import Data.Foldable (all, foldMap, foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.CodeGen.Bindings (extractUncurriedAbs)
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.EffectLoops
  ( discardEffectStmt
  , tryTranslateTailRecBind
  , tryTranslateTailRecLet
  )
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , captureVariable
  , closureCaptures
  , isSimpleBindingValue
  , renameLocal
  , totalUsagesOf
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Tco (containsNestedLoop, wrapLoopBody)
import Phpurs.CodeGen.Types (extractFuncType, getRetType, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (children)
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
import PureScript.Backend.Optimizer.Syntax as Syn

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
        Nothing ->
          let
            oldVarName = localId ident level
            -- Non-tail siblings (e.g. two call arguments) keep unique names because
            -- their statements run before either result expression is consumed.
            -- The dedicated suffix also separates slots from parameters/captures.
            varName = case ident of
              Nothing
                | isTail && Array.null loopCtx && not (Map.member oldVarName bound) &&
                    isSimpleBindingValue val ->
                    oldVarName <> "_slot"
              _ -> oldVarName <> "_" <> show nextId
            resVal = translateValue translate ctx nextId val
            newBound = Map.insert oldVarName varName bound
            nextCtx = ctx
              { boundVars = newBound
              , nullableMaybeVars = Map.delete oldVarName ctx.nullableMaybeVars
              , scalarRecordVars = Map.delete oldVarName ctx.scalarRecordVars
              }
            resBody = translate nextCtx (resVal.nextId + 1) body
          in
            { stmts: resVal.stmts <> [ PhpAssign varName resVal.expr ] <> resBody.stmts
            , expr: resBody.expr
            , nextId: resBody.nextId
            }
  where
  bound = ctx.boundVars
  loopCtx = ctx.loops
  isTail = ctx.isTail

-- | Deforest `let x = Data.String.CodeUnits.uncons s in case x of Nothing -> ...; Just { head, tail } -> ...`
-- | when `x` is only consumed via `x.value0.head` / `x.value0.tail`, avoiding both
-- | `Just` and `{ head, tail }` stdClass allocations on the ASCII fast path while
-- | preserving full UTF-16 code-unit fallback for non-ASCII leading bytes.
tryTranslateUnconsLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateUnconsLet translate ctx nextId ident level val body
  | ctx.moduleName == "Data_String_CodeUnits" = Nothing
  | otherwise =
      do
        sArg <- matchCodeUnitsUncons val
        { nothingBody, justBody } <- matchUnconsBranch ident level body
        if
          totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf nothingBody) == 0
            && onlyUsesUnconsHeadTail level justBody then
          let
            resS = translateValue translate ctx nextId sArg
            uid = resS.nextId
            sVar = "__uc_s_" <> show uid
            hVar = "__uc_h_" <> show uid
            tVar = "__uc_t_" <> show uid
            fbVar = "__uc_fb_" <> show uid
            resVar = "__t" <> show uid
            oldKey = localId ident level <> ".value0"
            fieldMap = Map.insert "head" hVar (Map.insert "tail" tVar Map.empty)
            justCtx = ctx
              { scalarRecordVars = Map.insert oldKey fieldMap ctx.scalarRecordVars }
            resNothing = translate ctx (uid + 1) nothingBody
            resJust = translate justCtx resNothing.nextId justBody
            asciiDecode =
              [ PhpIf
                  ( PhpBinOp "<"
                      (PhpNamedCall "\\ord" [ PhpArrayIndex (PhpVar sVar) (PhpInt 0) ])
                      (PhpInt Budget.asciiLimit)
                  )
                  [ PhpAssign hVar (PhpArrayIndex (PhpVar sVar) (PhpInt 0))
                  , PhpAssign tVar (PhpNamedCall "\\substr" [ PhpVar sVar, PhpInt 1 ])
                  ]
                  [ PhpAssign fbVar
                      ( PhpNamedCall
                          "\\Data\\String\\CodeUnits\\majData_majString_majCodemajUnits_uncons__phpurs_exact"
                          [ PhpVar sVar ]
                      )
                  , PhpAssign hVar
                      (PhpRecordAccess (PhpPropertyAccess (PhpVar fbVar) "value0") "head")
                  , PhpAssign tVar
                      (PhpRecordAccess (PhpPropertyAccess (PhpVar fbVar) "value0") "tail")
                  ]
              ]
            nothingStmts = resNothing.stmts <> [ PhpAssign resVar resNothing.expr ]
            justStmts = asciiDecode <> resJust.stmts <> [ PhpAssign resVar resJust.expr ]
          in
            Just
              { stmts: resS.stmts
                  <>
                    [ PhpAssign sVar resS.expr
                    , PhpAssign resVar PhpNull
                    , PhpIf (PhpBinOp "===" (PhpVar sVar) (PhpString "")) nothingStmts justStmts
                    ]
              , expr: PhpVar resVar
              , nextId: resJust.nextId
              }
        else Nothing
      where
      peelT (TcoExpr _ s) = case s of
        Typed _ inner -> peelT inner
        Syn.TypeApp inner _ -> peelT inner
        other -> other

      matchCodeUnitsUncons e = case peelT e of
        App fn args
          | Var (Qualified (Just (ModuleName "Data.String.CodeUnits")) (Ident "uncons")) <- peelT fn
          , [ sArg ] <- toArray args -> Just sArg
        _ -> Nothing

      isLocalTag tagName e = case peelT e of
        PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident n))) subj)
          | n == tagName
          , Local _ l <- peelT subj
          , l == level -> true
        _ -> false

      matchUnconsBranch _ _ e = case peelT e of
        Branch pairs def -> case toArray pairs of
          [ Pair c1 b1, Pair c2 b2 ] | Fail _ <- peelT def ->
            if isLocalTag "Nothing" c1 && isLocalTag "Just" c2 then
              Just { nothingBody: b1, justBody: b2 }
            else if isLocalTag "Just" c1 && isLocalTag "Nothing" c2 then
              Just { nothingBody: b2, justBody: b1 }
            else Nothing
          [ Pair c1 b1 ] ->
            if isLocalTag "Just" c1 then Just { nothingBody: def, justBody: b1 }
            else if isLocalTag "Nothing" c1 then Just { nothingBody: b1, justBody: def }
            else Nothing
          _ -> Nothing
        _ -> Nothing

      onlyUsesUnconsHeadTail :: Level -> TcoExpr -> Boolean
      onlyUsesUnconsHeadTail target = go
        where
        go (TcoExpr _ syntax) = case syntax of
          Accessor inner (GetProp prop)
            | prop == "head" || prop == "tail"
            , Accessor subj (GetCtorField _ _ _ _ "value0" 0) <- peelT inner
            , Local _ l <- peelT subj
            , l == target -> true
          Local _ l -> l /= target
          Let _ l v b -> go v && (l == target || go b)
          EffectBind _ l v b -> go v && (l == target || go b)
          Abs params b ->
            Array.any (\(Tuple _ l) -> l == target) (toArray params)
              || (totalUsagesOf (TcoLocal ident target) (tcoAnalysisOf b) == 0)
          UncurriedAbs params b ->
            Array.any (\(Tuple _ l) -> l == target) params
              || (totalUsagesOf (TcoLocal ident target) (tcoAnalysisOf b) == 0)
          UncurriedEffectAbs params b ->
            Array.any (\(Tuple _ l) -> l == target) params
              || (totalUsagesOf (TcoLocal ident target) (tcoAnalysisOf b) == 0)
          LetRec l binds b ->
            l == target || (all (\(Tuple _ v) -> go v) (toArray binds) && go b)
          other -> foldl (\acc child -> acc && go child) true other

-- | Deforest `let x = Data.String.CodeUnits.{charAt, indexOf, indexOf', lastIndexOf, lastIndexOf'} ...`
-- | and `let x = Data.Enum.charToEnum ... in body` when `x` is only inspected via
-- | `OpIsTag Data.Maybe.{Just,Nothing}` and `x.value0` without escaping or being
-- | captured by closures. Eliminates `new Data_Maybe_Just(...)` allocations.
tryTranslateNullableMaybeLet
  :: Translate
  -> TranslationContext
  -> Int
  -> Maybe Ident
  -> Level
  -> TcoExpr
  -> TcoExpr
  -> Maybe TranslationResult
tryTranslateNullableMaybeLet translate ctx nextId ident level val body =
  if not (onlyUsesMaybeTagAndVal ident level body) then Nothing
  else case matchCharToEnum val of
    Just cArg | ctx.moduleName /= "Data_Enum" ->
      let
        resC = translateValue translate ctx nextId cArg
        uid = resC.nextId
        cVar = "__ce_c_" <> show uid
        chVar = "__ce_ch_" <> show uid
        fbVar = "__ce_fb_" <> show uid
        oldKey = localId ident level
        nextCtx = ctx
          { nullableMaybeVars = Map.insert oldKey { varName: chVar, nonNegative: false }
              ctx.nullableMaybeVars
          , scalarRecordVars =
              Map.insert oldKey (Map.insert "value0" chVar Map.empty) ctx.scalarRecordVars
          }
        resBody = translate nextCtx (uid + 1) body
        inAscii = PhpBinOp "&&" (PhpBinOp ">=" (PhpVar cVar) (PhpInt 0))
          (PhpBinOp "<" (PhpVar cVar) (PhpInt Budget.asciiLimit))
        decodeStmt = PhpIf inAscii
          [ PhpAssign chVar (PhpNamedCall "\\chr" [ PhpVar cVar ]) ]
          [ PhpAssign fbVar
              ( PhpNamedCall "\\Data\\Enum\\majData_majEnum_charmajTomajEnum__phpurs_exact"
                  [ PhpVar cVar ]
              )
          , PhpAssign chVar
              ( PhpTernary
                  (PhpInstanceOf (PhpVar fbVar) "\\Data\\Maybe\\Data_Maybe_Just")
                  (PhpPropertyAccess (PhpVar fbVar) "value0")
                  PhpNull
              )
          ]
      in
        Just
          { stmts: resC.stmts <> [ PhpAssign cVar resC.expr, decodeStmt ] <> resBody.stmts
          , expr: resBody.expr
          , nextId: resBody.nextId
          }
    _ | ctx.moduleName == "Data_String_CodeUnits" -> Nothing
    _ -> case matchNullableCall val of
      Nothing -> Nothing
      Just { helper, args, swapFirstTwo, prefix, nonNegative } ->
        let
          resArgs = translateValues translate ctx nextId args
          callArgs =
            if swapFirstTwo then case resArgs.exprs of
              [ a, b ] -> [ b, a ]
              other -> other
            else resArgs.exprs
          varName = prefix <> show resArgs.nextId
          oldKey = localId ident level
          nextCtx = ctx
            { nullableMaybeVars = Map.insert oldKey { varName, nonNegative } ctx.nullableMaybeVars
            , scalarRecordVars =
                Map.insert oldKey (Map.insert "value0" varName Map.empty) ctx.scalarRecordVars
            }
          resBody = translate nextCtx (resArgs.nextId + 1) body
        in
          Just
            { stmts: resArgs.stmts <> [ PhpAssign varName (PhpNamedCall helper callArgs) ]
                <> resBody.stmts
            , expr: resBody.expr
            , nextId: resBody.nextId
            }
  where
  peelT (TcoExpr _ s) = case s of
    Typed _ inner -> peelT inner
    Syn.TypeApp inner _ -> peelT inner
    other -> other

  matchCharToEnum e = case peelT e of
    App fn args
      | Var (Qualified (Just (ModuleName "Data.Enum")) (Ident "charToEnum")) <- peelT fn
      , [ cArg ] <- toArray args -> Just cArg
    _ -> Nothing

  matchNullableCall e = case peelT e of
    App fn args -> case peelT fn, toArray args of
      Var (Qualified (Just (ModuleName "Data.String.CodeUnits")) (Ident name)), xs ->
        case name, xs of
          "charAt", [ iArg, sArg ] ->
            Just
              { helper: "\\Data\\String\\CodeUnits\\phpurs_cu_char_at"
              , args: [ iArg, sArg ]
              , swapFirstTwo: true
              , prefix: "__cu_ch_"
              , nonNegative: false
              }
          "indexOf", [ patArg, sArg ] ->
            Just
              { helper: "\\Data\\String\\CodeUnits\\phpurs_cu_index_of"
              , args: [ patArg, sArg ]
              , swapFirstTwo: false
              , prefix: "__cu_io_"
              , nonNegative: true
              }
          "indexOf'", [ patArg, startArg, sArg ] ->
            Just
              { helper: "\\Data\\String\\CodeUnits\\phpurs_cu_index_of_at"
              , args: [ patArg, startArg, sArg ]
              , swapFirstTwo: false
              , prefix: "__cu_io_"
              , nonNegative: true
              }
          "lastIndexOf", [ patArg, sArg ] ->
            Just
              { helper: "\\Data\\String\\CodeUnits\\phpurs_cu_last_index_of"
              , args: [ patArg, sArg ]
              , swapFirstTwo: false
              , prefix: "__cu_lio_"
              , nonNegative: true
              }
          "lastIndexOf'", [ patArg, startArg, sArg ] ->
            Just
              { helper: "\\Data\\String\\CodeUnits\\phpurs_cu_last_index_of_at"
              , args: [ patArg, startArg, sArg ]
              , swapFirstTwo: false
              , prefix: "__cu_lio_"
              , nonNegative: true
              }
          _, _ -> Nothing
      _, _ -> Nothing
    _ -> Nothing

  onlyUsesMaybeTagAndVal :: Maybe Ident -> Level -> TcoExpr -> Boolean
  onlyUsesMaybeTagAndVal targetIdent target = go
    where
    go (TcoExpr _ syntax) = case syntax of
      PrimOp (Op1 (OpIsTag (Qualified (Just (ModuleName "Data.Maybe")) (Ident tag))) subj)
        | (tag == "Just" || tag == "Nothing")
        , Local _ l <- peelT subj
        , l == target -> true
      Accessor subj (GetCtorField _ _ _ _ "value0" 0)
        | Local _ l <- peelT subj
        , l == target -> true
      Local _ l -> l /= target
      Let _ l v b -> go v && (l == target || go b)
      EffectBind _ l v b -> go v && (l == target || go b)
      Abs params b ->
        Array.any (\(Tuple _ l) -> l == target) (toArray params)
          || (totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf b) == 0)
      UncurriedAbs params b ->
        Array.any (\(Tuple _ l) -> l == target) params
          || (totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf b) == 0)
      UncurriedEffectAbs params b ->
        Array.any (\(Tuple _ l) -> l == target) params
          || (totalUsagesOf (TcoLocal targetIdent target) (tcoAnalysisOf b) == 0)
      LetRec l binds b ->
        l == target || (all (\(Tuple _ v) -> go v) (toArray binds) && go b)
      other -> foldl (\acc child -> acc && go child) true other

translateLetRec
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Level
  -> NEA.NonEmptyArray (Tuple Ident TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateLetRec translate ctx nextId tcoExpr lvl binds body =
  let
    bindings = toArray binds :: Array (Tuple Ident TcoExpr)
    oldNewPairs = map
      ( \(Tuple ident _) ->
          let
            oldName = localId (Just ident) lvl
          in
            { oldName, newName: oldName <> "_" <> show nextId }
      )
      bindings
    newBound = foldl (\acc pair -> Map.insert pair.oldName pair.newName acc) bound oldNewPairs
    recCtx = ctx { recursiveVars = recVars <> map _.newName oldNewPairs, boundVars = newBound }
    initStmts = map (\pair -> PhpAssign pair.newName (PhpNull)) oldNewPairs
    -- Loop lowering handles a single recursive function. Match that shape
    -- directly rather than constructing and searching a singleton loop table.
    loopBinding = case bindings of
      [ Tuple ident value ] | (unwrap (tcoAnalysisOf tcoExpr)).role.isLoop ->
        map (\fn -> { ident, name: renameLocal recCtx (localId (Just ident) lvl), value, fn })
          (extractUncurriedAbs value)
      _ -> Nothing
  in
    case loopBinding of
      Just { ident, name, value, fn } ->
        case extractImmediateSelfCall ident lvl (Array.length fn.args) body of
          Just initArgs ->
            let
              resInit = translateValues translate ctx nextId initArgs
              inlineParams = Array.mapWithIndex
                (\i p -> p <> "_il_" <> show nextId <> "_" <> show i)
                fn.args
              inlineBound = foldl
                (\m (Tuple oldP newP) -> Map.insert oldP newP m)
                recCtx.boundVars
                (Array.zip fn.args inlineParams)
              inlineLoop =
                { ident: name
                , params: inlineParams
                , varPrefix: "__tco_var_" <> name <> "_" <> show nextId <> "_"
                , labelName: "tco_loop_" <> name <> "_" <> show nextId
                , direct: ctx.allowDirect && not (containsNestedLoop fn.body)
                , effectLoop: false
                }
              resInline = translate
                ( recCtx
                    { boundVars = inlineBound
                    , loops = [ inlineLoop ]
                    , isTail = true
                    , inEffectBlock = false
                    }
                )
                resInit.nextId
                fn.body
            in
              if not (mentionsVar name resInline.stmts) && not (mentionsVar name [ resInline.expr ]) then
                let
                  initAssigns =
                    if inlineLoop.direct then
                      Array.zipWith PhpAssign inlineParams resInit.exprs
                    else
                      Array.zipWith (\p e -> PhpAssign (inlineLoop.varPrefix <> p) e) inlineParams
                        resInit.exprs
                  prologue =
                    if inlineLoop.direct then [ PhpLabel inlineLoop.labelName ]
                    else
                      [ PhpLabel inlineLoop.labelName ]
                        <> map (\p -> PhpAssign p (PhpVar (inlineLoop.varPrefix <> p))) inlineParams
                in
                  { stmts: resInit.stmts <> initAssigns <> prologue <> resInline.stmts
                  , expr: resInline.expr
                  , nextId: resInline.nextId
                  }
              else
                emitLoopClosure recCtx initStmts name value fn
          Nothing -> emitLoopClosure recCtx initStmts name value fn

      Nothing -> translateLetRecBindings translate recCtx lvl nextId initStmts bindings body
  where
  bound = ctx.boundVars
  loopCtx = ctx.loops
  recVars = ctx.recursiveVars

  emitLoopClosure recCtx initStmts name value fn =
    let
      loop =
        { ident: name
        , params: fn.args
        , varPrefix: "__tco_var_" <> name <> "_" <> show nextId <> "_"
        , labelName: "tco_loop_" <> name <> "_" <> show nextId
        , direct: ctx.allowDirect && Array.null loopCtx && not (containsNestedLoop fn.body)
        , effectLoop: false
        }
      loopBound = foldl (flip Map.delete) recCtx.boundVars fn.args
      resFnBody = translate
        ( recCtx
            { boundVars = loopBound, loops = [ loop ], isTail = true, inEffectBlock = false }
        )
        nextId
        fn.body
      loopBodyStmts = wrapLoopBody loop resFnBody
      mappedFvs = Array.filter
        (\v -> not (Array.elem v fn.args) && (v /= name || mentionsVar name loopBodyStmts))
        (map (renameLocal recCtx) fn.fvs)
      captures = Array.nub (map (captureVariable recCtx) mappedFvs)
      outerLoopCaptures = foldMap
        ( \outer -> map
            (\param -> "&" <> (if outer.direct then param else outer.varPrefix <> param))
            outer.params
        )
        loopCtx
      types = extractFuncType value
      params = zipArgsWithTypes fn.args types
      returnType = getRetType (Array.length fn.args) types
      wrapper = PhpAssign name
        ( PhpFunction (outerLoopCaptures <> captures) params returnType
            loopBodyStmts
        )
      resBody = translate recCtx (nextId + 1) body
    in
      { stmts: initStmts <> [ wrapper ] <> resBody.stmts
      , expr: resBody.expr
      , nextId: resBody.nextId
      }

extractImmediateSelfCall :: Ident -> Level -> Int -> TcoExpr -> Maybe (Array TcoExpr)
extractImmediateSelfCall ident lvl arity body =
  if totalUsagesOf (TcoLocal (Just ident) lvl) (tcoAnalysisOf body) /= 1 then Nothing
  else case peelTco body of
    App _ _ ->
      let
        Tuple head allArgs = collectFlatTcoApps body
      in
        if Array.length allArgs == arity && isSelfLocal ident lvl head then
          Just allArgs
        else Nothing
    UncurriedApp fnExpr args
      | Array.length args == arity && isSelfLocal ident lvl fnExpr ->
          Just args
    _ -> Nothing
  where
  collectFlatTcoApps e = case peelTco e of
    App fnExpr args ->
      let
        Tuple h earlier = collectFlatTcoApps fnExpr
      in
        Tuple h (earlier <> toArray args)
    _ -> Tuple e []

  peelTco (TcoExpr _ s) = case s of
    Typed _ inner -> peelTco inner
    TypeApp inner _ -> peelTco inner
    _ -> s

  isSelfLocal targetId targetLvl expr = case peelTco expr of
    Local (Just id) l -> id == targetId && l == targetLvl
    Local Nothing l -> l == targetLvl
    _ -> false

mentionsVar :: String -> Array PhpExpr -> Boolean
mentionsVar target = Array.any go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpFunction caps _ _ body ->
      Array.any (\c -> c == target || c == ("&" <> target)) caps || Array.any go body
    PhpCompactFunction caps _ _ body ->
      Array.any (\c -> c == target || c == ("&" <> target)) caps || Array.any go body
    other -> Array.any go (children other)

translateLetRecBindings
  :: Translate
  -> TranslationContext
  -> Level
  -> Int
  -> Array PhpExpr
  -> Array (Tuple Ident TcoExpr)
  -> TcoExpr
  -> TranslationResult
translateLetRecBindings translate recCtx lvl nextId initStmts bindings body =
  let
    accBinds = foldl
      ( \acc (Tuple ident val) ->
          let
            newName = renameLocal recCtx (localId (Just ident) lvl)
            res = translateValue translate recCtx acc.nextId val
          in
            { stmts: acc.stmts <> res.stmts <> [ PhpAssign newName res.expr ]
            , nextId: res.nextId
            }
      )
      { stmts: initStmts, nextId: nextId + 1 }
      bindings
    resBody = translate recCtx accBinds.nextId body
  in
    { stmts: accBinds.stmts <> resBody.stmts, expr: resBody.expr, nextId: resBody.nextId }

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
    Nothing ->
      let
        resVal = translate ((valueContext ctx) { inEffectBlock = true }) nextId val
        valExpr = executeIfOpaque val resVal.expr
      in
        if totalUsagesOf (TcoLocal ident level) (tcoAnalysisOf body) == 0 then
          let
            execStmt = discardEffectStmt val resVal.expr
            resBody = translate (ctx { inEffectBlock = true, inEffectTail = true }) resVal.nextId
              body
            bodyExpr =
              if endsWithGoto resBody.stmts then resBody.expr
              else executeIfOpaque body resBody.expr
          in
            { stmts: resVal.stmts <> execStmt <> resBody.stmts
            , expr: bodyExpr
            , nextId: resBody.nextId
            }
        else
          let
            oldVarName = localId ident level
            varName = oldVarName <> "_" <> show nextId
            newBound = Map.insert oldVarName varName bound
            resBody = translate
              (ctx { boundVars = newBound, inEffectBlock = true, inEffectTail = true })
              (resVal.nextId + 1)
              body
            bodyExpr =
              if endsWithGoto resBody.stmts then resBody.expr
              else executeIfOpaque body resBody.expr
          in
            { stmts: resVal.stmts <> [ PhpAssign varName valExpr ] <> resBody.stmts
            , expr: bodyExpr
            , nextId: resBody.nextId
            }
  where
  bound = ctx.boundVars

  endsWithGoto stmts = case Array.last stmts of
    Just (PhpGoto _) -> true
    _ -> false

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
    res = translate ((valueContext ctx) { inEffectBlock = true }) nextId e
    useVars = closureCaptures ctx tcoExpr
  in
    { stmts: []
    , expr: PhpFunction useVars [] "" (res.stmts <> [ PhpReturn res.expr ])
    , nextId: res.nextId
    }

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
    tmpVar = "__t" <> show resDef.nextId
    labelName = "end_branch_" <> show resDef.nextId
    accPairs = foldl
      ( \acc (Pair condExpr@(TcoExpr _ _cond) bodyExpr@(TcoExpr _ _body)) ->
          let
            resCond = translateValue translate ctx acc.nextId condExpr
            resBody = translate ctx resCond.nextId bodyExpr
            ifNode = PhpIf resCond.expr
              (resBody.stmts <> [ PhpAssign tmpVar resBody.expr, PhpGoto labelName ])
              []
          in
            { stmts: acc.stmts <> resCond.stmts <> [ ifNode ], nextId: resBody.nextId }
      )
      { stmts: [], nextId: resDef.nextId + 1 }
      (toArray pairs)

    finalDef = resDef.stmts <> [ PhpAssign tmpVar resDef.expr, PhpLabel labelName ]

    extractMatch :: Array PhpExpr -> Array PhpExpr -> Maybe PhpExpr
    extractMatch ifNodes defStmts = case Array.uncons ifNodes of
      Nothing -> Nothing
      Just { head: PhpIf (PhpBinOp "===" subj val) [ PhpAssign tVar body, PhpGoto _ ] [], tail }
        | tVar == tmpVar ->
            let
              checkTail
                :: Array PhpExpr
                -> Array { val :: PhpExpr, body :: PhpExpr }
                -> Maybe (Array { val :: PhpExpr, body :: PhpExpr })
              checkTail rest acc = case Array.uncons rest of
                Nothing -> Just acc
                Just
                  { head: PhpIf (PhpBinOp "===" s v) [ PhpAssign tVar2 b, PhpGoto _ ] []
                  , tail: t
                  } | s == subj && tVar2 == tmpVar -> checkTail t
                  (Array.snoc acc { val: v, body: b })
                _ -> Nothing
            in
              case checkTail tail [ { val, body } ] of
                Just validCases ->
                  if Array.length defStmts == 2 then
                    case Array.index defStmts 0 of
                      Just (PhpAssign tVar3 defExpr) | tVar3 == tmpVar -> Just
                        (PhpMatch subj validCases defExpr)
                      _ -> Nothing
                  else Nothing
                Nothing -> Nothing
      _ -> Nothing

  in
    case extractMatch accPairs.stmts finalDef of
      Just matchExpr -> { stmts: [], expr: matchExpr, nextId: accPairs.nextId }
      Nothing ->
        { stmts: [ PhpAssign tmpVar (PhpNull) ] <> accPairs.stmts <> finalDef
        , expr: PhpVar tmpVar
        , nextId: accPairs.nextId
        }
