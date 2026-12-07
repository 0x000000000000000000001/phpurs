-- | Expression-shaped translation rules: literals, variables, calls and
-- | closures.
module Phpurs.CodeGen.Expr.Terms
  ( translateAbs
  , translateAccessor
  , translateApp
  , translateLit
  , translateLocal
  , translateUncurriedAbs
  , translateUncurriedApp
  , translateUncurriedEffectAbs
  , translateUncurriedEffectApp
  , translateVar
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty (toArray)
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult, valueContext)
import Phpurs.CodeGen.Effects (executeIfOpaque)
import Phpurs.CodeGen.Expr.ArrayLoops (translateArrayLoopCall)
import Phpurs.CodeGen.Expr.EffectLoops (translateEffectLoopCall)
import Phpurs.CodeGen.Expr.PureLoops (translatePureRecCall)
import Phpurs.CodeGen.Expr.Support
  ( Translate
  , closureCaptures
  , flattenApp
  , renameLocal
  , translateValue
  , translateValues
  )
import Phpurs.CodeGen.Tco (findTailTarget, translateTailJump)
import Phpurs.CodeGen.Types (extractFuncType, getRetType, zipArgsWithTypes)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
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
  )

translateLit :: Translate -> TranslationContext -> Int -> Literal TcoExpr -> TranslationResult
translateLit translate ctx nextId lit =
  case lit of
    LitInt i -> { stmts: [], expr: PhpInt i, nextId }
    LitNumber n -> { stmts: [], expr: PhpNumber n, nextId }
    LitString s -> { stmts: [], expr: PhpString s, nextId }
    LitChar c ->
      { stmts: [], expr: PhpString (String.singleton (String.codePointFromChar c)), nextId }
    LitBoolean b -> { stmts: [], expr: PhpBoolean b, nextId }
    LitArray arr ->
      let
        result = translateValues translate ctx nextId arr
      in
        { stmts: result.stmts, expr: PhpArray result.exprs, nextId: result.nextId }
    LitRecord rec ->
      let
        acc = foldl
          ( \a (Prop key val@(TcoExpr _ _)) ->
              let
                res = translateValue translate ctx a.nextId val
              in
                { stmts: a.stmts <> res.stmts
                , exprs: Array.snoc a.exprs { key, value: res.expr }
                , nextId: res.nextId
                }
          )
          { stmts: [], exprs: [], nextId }
          rec
      in
        { stmts: acc.stmts, expr: PhpAssocArray acc.exprs, nextId: acc.nextId }

translateVar :: Translate -> Int -> Maybe ModuleName -> String -> TranslationResult
translateVar _translate nextId moduleName name =
  { stmts: []
  , expr: PhpGlobalVar (map (\(ModuleName m) -> String.split (Pattern ".") m) moduleName) name
  , nextId
  }

translateLocal
  :: Translate -> TranslationContext -> Int -> Maybe Ident -> Level -> TranslationResult
translateLocal _translate ctx nextId ident level =
  { stmts: [], expr: PhpVar (renameLocal ctx (localId ident level)), nextId }

translateApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> NEA.NonEmptyArray TcoExpr
  -> TranslationResult
translateApp translate ctx nextId tcoExpr fn args =
  let
    Tuple flatFn flatArgs = flattenApp tcoExpr
    tailTarget = case flatFn of
      TcoExpr _ (Local ident level) ->
        findTailTarget ctx (renameLocal ctx (localId ident level))
      TcoExpr _ (Var (Qualified mbMod (Ident name))) ->
        let
          fullName =
            fromMaybe ""
              ( map (\(ModuleName m) -> String.joinWith "_" (String.split (Pattern ".") m) <> "_")
                  mbMod
              ) <> name
        in
          findTailTarget ctx fullName
      _ -> Nothing
  in
    case tailTarget of
      Just loop -> translateTailJump loop
        (translateValues translate ctx nextId flatArgs)
      Nothing -> case translateEffectLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
          Just lowered -> lowered
          Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
            Just lowered -> lowered
            Nothing -> case translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs of
              Just intrinsic -> intrinsic
              Nothing ->
                let
                  resFn = translateValue translate ctx nextId fn
                  resArgs = translateValues translate ctx resFn.nextId (toArray args)
                  curriedCall = foldl (\acc expr -> PhpCall acc [ expr ]) resFn.expr resArgs.exprs
                in
                  { stmts: resFn.stmts <> resArgs.stmts, expr: curriedCall, nextId: resArgs.nextId }

translatePrimitiveIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translatePrimitiveIntrinsic translate ctx nextId flatFn flatArgs = case flatFn of
  TcoExpr _ (Var (Qualified (Just (ModuleName modName)) (Ident fnName))) ->
    case modName, fnName, flatArgs of
      "Data.Enum", "toCharCode", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          b0Var = "__b0_" <> show bindArg.nextId
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_tomajCharmajCode__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
                <>
                  [ PhpAssign b0Var (PhpNamedCall "\\ord" [ PhpArrayIndex bindArg.ref (PhpInt 0) ])
                  ]
            , expr: PhpTernary (PhpBinOp "<" (PhpVar b0Var) (PhpInt 128)) (PhpVar b0Var) fallback
            , nextId: bindArg.nextId + 1
            }
      "Data.Enum", "fromCharCode", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          inAscii = PhpBinOp "&&"
            (PhpBinOp ">=" bindArg.ref (PhpInt 0))
            (PhpBinOp "<" bindArg.ref (PhpInt 128))
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_frommajCharmajCode__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
            , expr: PhpTernary inAscii (PhpNamedCall "\\chr" [ bindArg.ref ]) fallback
            , nextId: bindArg.nextId
            }
      "Data.Enum", "charToEnum", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          bindArg = bindSimple resArg.nextId "__cc_" resArg.expr
          inAscii = PhpBinOp "&&"
            (PhpBinOp ">=" bindArg.ref (PhpInt 0))
            (PhpBinOp "<" bindArg.ref (PhpInt 128))
          justAscii = PhpNew "\\Data\\Maybe\\Data_Maybe_Just"
            [ PhpNamedCall "\\chr" [ bindArg.ref ] ]
          fallback = PhpNamedCall "\\Data\\Enum\\majData_majEnum_charmajTomajEnum__phpurs_exact"
            [ bindArg.ref ]
        in
          Just
            { stmts: resArg.stmts <> bindArg.stmts
            , expr: PhpTernary inAscii justAscii fallback
            , nextId: bindArg.nextId
            }
      "Data.Int", "toNumber", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall "\\floatval" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Lazy", "defer", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNew "\\Data\\Lazy\\Phpurs_Lazy" [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Lazy", "force", [ arg ] ->
        let
          resArg = translateValue translate ctx nextId arg
          lzVar = "__lz_" <> show resArg.nextId
        in
          Just
            { stmts: resArg.stmts <> [ PhpAssign lzVar resArg.expr ]
            , expr: PhpTernary
                (PhpPropertyAccess (PhpVar lzVar) "done")
                (PhpPropertyAccess (PhpVar lzVar) "v")
                (PhpRaw ("($" <> lzVar <> ")->force()"))
            , nextId: resArg.nextId + 1
            }
      "Data.Number", name, [ arg ] | Just phpFn <- unaryNumberBuiltin name ->
        let
          resArg = translateValue translate ctx nextId arg
        in
          Just
            { stmts: resArg.stmts
            , expr: PhpNamedCall phpFn [ resArg.expr ]
            , nextId: resArg.nextId
            }
      "Data.Number", name, [ a, b ] | Just phpFn <- binaryNumberBuiltin name ->
        let
          resA = translateValue translate ctx nextId a
          resB = translateValue translate ctx resA.nextId b
        in
          Just
            { stmts: resA.stmts <> resB.stmts
            , expr: PhpNamedCall phpFn [ resA.expr, resB.expr ]
            , nextId: resB.nextId
            }
      _, _, _ -> Nothing
  _ -> Nothing
  where
  bindSimple nid prefix e = case e of
    PhpVar _ -> { stmts: [], ref: e, nextId: nid }
    PhpInt _ -> { stmts: [], ref: e, nextId: nid }
    PhpNumber _ -> { stmts: [], ref: e, nextId: nid }
    PhpString _ -> { stmts: [], ref: e, nextId: nid }
    _ ->
      let
        v = prefix <> show nid
      in
        { stmts: [ PhpAssign v e ], ref: PhpVar v, nextId: nid + 1 }

  unaryNumberBuiltin = case _ of
    "abs" -> Just "\\abs"
    "acos" -> Just "\\acos"
    "asin" -> Just "\\asin"
    "atan" -> Just "\\atan"
    "ceil" -> Just "\\ceil"
    "cos" -> Just "\\cos"
    "exp" -> Just "\\exp"
    "floor" -> Just "\\floor"
    "isFinite" -> Just "\\is_finite"
    "isNaN" -> Just "\\is_nan"
    "log" -> Just "\\log"
    "round" -> Just "\\round"
    "sin" -> Just "\\sin"
    "sqrt" -> Just "\\sqrt"
    "tan" -> Just "\\tan"
    _ -> Nothing

  binaryNumberBuiltin = case _ of
    "atan2" -> Just "\\atan2"
    "pow" -> Just "\\pow"
    "remainder" -> Just "\\fmod"
    _ -> Nothing

translateUncurriedApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedApp translate ctx nextId tcoExpr fn args =
  case translateEffectLoopCall translate ctx nextId tcoExpr of
    Just lowered -> lowered
    Nothing -> case translatePureRecCall translate ctx nextId tcoExpr of
      Just lowered -> lowered
      Nothing -> case translateArrayLoopCall translate ctx nextId tcoExpr of
        Just lowered -> lowered
        Nothing -> case translateUncurriedIntrinsic translate ctx nextId fn args of
          Just intrinsic -> intrinsic
          Nothing ->
            let
              resFn = translateValue translate ctx nextId fn
              resArgs = translateValues translate ctx resFn.nextId args
              tailTarget = case resFn.expr of
                PhpGlobalVar mbMod name ->
                  let
                    fullName = fromMaybe "" (map (\m -> String.joinWith "_" m <> "_") mbMod) <> name
                  in
                    findTailTarget ctx fullName
                PhpVar name -> findTailTarget ctx name
                _ -> Nothing
            in
              case tailTarget of
                Just loop -> translateTailJump loop resArgs
                Nothing ->
                  { stmts: resFn.stmts <> resArgs.stmts
                  , expr: PhpCall resFn.expr resArgs.exprs
                  , nextId: resArgs.nextId
                  }

translateUncurriedEffectApp
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> TranslationResult
translateUncurriedEffectApp translate ctx nextId fn args =
  case translateUncurriedEffectIntrinsic translate ctx nextId fn args of
    Just lowered -> lowered
    Nothing ->
      let
        resFn = translateValue translate ctx nextId fn
        resArgs = translateValues translate ctx resFn.nextId args
      in
        { stmts: resFn.stmts <> resArgs.stmts
        , expr: PhpCall resFn.expr resArgs.exprs
        , nextId: resArgs.nextId
        }

translateUncurriedIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedIntrinsic translate ctx nextId fn args = case peelFn fn, args of
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "unsafeIndexImpl")), [ xs, i ] ->
    let
      resXs = translateValue translate ctx nextId xs
      resI = translateValue translate ctx resXs.nextId i
    in
      Just
        { stmts: resXs.stmts <> resI.stmts
        , expr: PhpArrayIndex resXs.expr resI.expr
        , nextId: resI.nextId
        }
  Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl")), [ justE, nothingE, xs, i ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        let
          resXs = translateValue translate ctx nextId xs
          resI = translateValue translate ctx resXs.nextId i
          baseId = resI.nextId
          xsVar = "__ai_xs_" <> show baseId
          iVar = "__ai_i_" <> show baseId
          inBounds = PhpBinOp "&&"
            (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
            (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ PhpVar xsVar ]))
        in
          Just
            { stmts: resXs.stmts <> resI.stmts
                <> [ PhpAssign xsVar resXs.expr, PhpAssign iVar resI.expr ]
            , expr: PhpTernary inBounds
                ( PhpNew "\\Data\\Maybe\\Data_Maybe_Just"
                    [ PhpArrayIndex (PhpVar xsVar) (PhpVar iVar) ]
                )
                (PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance")
            , nextId: baseId + 1
            }
  _, _ -> Nothing
  where
  peelFn (TcoExpr _ s) = case s of
    Typed _ inner -> peelFn inner
    TypeApp inner _ -> peelFn inner
    other -> other
  isMaybeJust e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
    _ -> false
  isMaybeNothing e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
    _ -> false

translateUncurriedEffectIntrinsic
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array TcoExpr
  -> Maybe TranslationResult
translateUncurriedEffectIntrinsic translate ctx nextId fn args = case peelFn fn, args of
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "peekImpl")), [ justE, nothingE, i, xs ]
    | isMaybeJust justE && isMaybeNothing nothingE ->
        let
          resI = translateValue translate ctx nextId i
          resXs = translateValue translate ctx resI.nextId xs
          baseId = resXs.nextId
          iVar = "__st_i_" <> show baseId
          xsVar = "__st_a_" <> show baseId
          arrExpr = PhpPropertyAccess (PhpVar xsVar) "value"
          inBounds = PhpBinOp "&&"
            (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
            (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ arrExpr ]))
        in
          Just
            { stmts: resI.stmts <> resXs.stmts
                <> [ PhpAssign iVar resI.expr, PhpAssign xsVar resXs.expr ]
            , expr: PhpTernary inBounds
                (PhpNew "\\Data\\Maybe\\Data_Maybe_Just" [ PhpArrayIndex arrExpr (PhpVar iVar) ])
                (PhpRaw "\\Data\\Maybe\\Data_Maybe_Nothing::$instance")
            , nextId: baseId + 1
            }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pokeImpl")), [ i, val, xs ] ->
    let
      resI = translateValue translate ctx nextId i
      resV = translateValue translate ctx resI.nextId val
      resXs = translateValue translate ctx resV.nextId xs
      baseId = resXs.nextId
      iVar = "__st_i_" <> show baseId
      xsVar = "__st_a_" <> show baseId
      okVar = "__st_ok_" <> show baseId
      arrExpr = PhpPropertyAccess (PhpVar xsVar) "value"
      inBounds = PhpBinOp "&&"
        (PhpBinOp ">=" (PhpVar iVar) (PhpInt 0))
        (PhpBinOp "<" (PhpVar iVar) (PhpNamedCall "\\count" [ arrExpr ]))
    in
      Just
        { stmts: resI.stmts <> resV.stmts <> resXs.stmts <>
            [ PhpAssign iVar resI.expr
            , PhpAssign xsVar resXs.expr
            , PhpAssign okVar (PhpBoolean false)
            , PhpIf inBounds
                [ PhpAssignExpr (PhpRaw ("($" <> xsVar <> ")->{'value'}[$" <> iVar <> "]"))
                    resV.expr
                , PhpAssign okVar (PhpBoolean true)
                ]
                []
            ]
        , expr: PhpVar okVar
        , nextId: baseId + 1
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "pushImpl")), [ val, xs ] ->
    let
      resV = translateValue translate ctx nextId val
      resXs = translateValue translate ctx resV.nextId xs
      baseId = resXs.nextId
      xsVar = "__st_a_" <> show baseId
    in
      Just
        { stmts: resV.stmts <> resXs.stmts <>
            [ PhpAssign xsVar resXs.expr
            , PhpAssignExpr (PhpRaw ("($" <> xsVar <> ")->{'value'}[]")) resV.expr
            ]
        , expr: PhpNamedCall "\\count" [ PhpPropertyAccess (PhpVar xsVar) "value" ]
        , nextId: baseId + 1
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "lengthImpl")), [ xs ] ->
    let
      resXs = translateValue translate ctx nextId xs
    in
      Just
        { stmts: resXs.stmts
        , expr: PhpNamedCall "\\count" [ PhpPropertyAccess resXs.expr "value" ]
        , nextId: resXs.nextId
        }
  Var (Qualified (Just (ModuleName "Data.Array.ST")) (Ident "unsafeFreezeImpl")), [ xs ] ->
    let
      resXs = translateValue translate ctx nextId xs
    in
      Just
        { stmts: resXs.stmts
        , expr: PhpPropertyAccess resXs.expr "value"
        , nextId: resXs.nextId
        }
  _, _ -> Nothing
  where
  peelFn (TcoExpr _ s) = case s of
    Typed _ inner -> peelFn inner
    TypeApp inner _ -> peelFn inner
    other -> other
  isMaybeJust e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) -> true
    _ -> false
  isMaybeNothing e = case peelFn e of
    Var (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) -> true
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Nothing")) _ _ _ [] -> true
    _ -> false

translateAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> NEA.NonEmptyArray (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateAbs translate ctx nextId tcoExpr args body =
  let
    flattened = flattenNestedAbs (map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray args)) body
    argsArray = flattened.args
    innerBody = flattened.body
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray

    resBody = translate
      ((valueContext ctx) { boundVars = bodyBound, scalarRecordVars = bodyScalars, isTail = true })
      nextId
      innerBody
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType
        (resBody.stmts <> [ PhpReturn resBody.expr ])
    , nextId: resBody.nextId
    }
  where
  flattenNestedAbs acc expr@(TcoExpr _ syntax) = case syntax of
    Abs more inner ->
      flattenNestedAbs (acc <> map (\(Tuple mbI lvl) -> localId mbI lvl) (toArray more)) inner
    Typed _ inner ->
      let
        nested = flattenNestedAbs acc inner
      in
        if Array.length nested.args > Array.length acc then nested
        else { args: acc, body: expr }
    _ -> { args: acc, body: expr }

translateUncurriedAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedAbs translate ctx nextId tcoExpr args body =
  let
    argsArray = map (\(Tuple mbI lvl) -> localId mbI lvl) args
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray

    resBody = translate
      ((valueContext ctx) { boundVars = bodyBound, scalarRecordVars = bodyScalars, isTail = true })
      nextId
      body
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType
        (resBody.stmts <> [ PhpReturn resBody.expr ])
    , nextId: resBody.nextId
    }

translateUncurriedEffectAbs
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> Array (Tuple (Maybe Ident) Level)
  -> TcoExpr
  -> TranslationResult
translateUncurriedEffectAbs translate ctx nextId tcoExpr args body =
  let
    argsArray = map (\(Tuple mbI lvl) -> localId mbI lvl) args
    useVars = closureCaptures ctx tcoExpr
    bodyBound = foldl (flip Map.delete) ctx.boundVars argsArray
    bodyScalars = foldl (flip Map.delete) ctx.scalarRecordVars argsArray
    resBody = translate
      ( (valueContext ctx)
          { boundVars = bodyBound, scalarRecordVars = bodyScalars, inEffectBlock = true }
      )
      nextId
      body
    types = extractFuncType tcoExpr
    argsWithTypes = zipArgsWithTypes argsArray types
    retType = getRetType (Array.length argsArray) types
    -- Saturating an EffectFn executes its body once. Explicit effect nodes
    -- have already been lowered to statements and a result; that result may
    -- itself be an action or canceler and must not be executed here.
    bodyExpr = executeIfOpaque body resBody.expr
  in
    { stmts: []
    , expr: PhpFunction useVars argsWithTypes retType (resBody.stmts <> [ PhpReturn bodyExpr ])
    , nextId: resBody.nextId
    }

translateAccessor
  :: Translate
  -> TranslationContext
  -> Int
  -> TcoExpr
  -> BackendAccessor
  -> TranslationResult
translateAccessor translate ctx nextId e acc =
  case scalarFieldName acc, peelLocalName e of
    Just prop, Just localName
      | Just fields <- Map.lookup localName ctx.scalarRecordVars
      , Just scalarVar <- Map.lookup prop fields ->
          { stmts: [], expr: PhpVar scalarVar, nextId }
    _, _ ->
      let
        res = translateValue translate ctx nextId e
      in
        case acc of
          GetProp prop ->
            { stmts: res.stmts, expr: PhpRecordAccess res.expr prop, nextId: res.nextId }
          GetIndex idx ->
            { stmts: res.stmts, expr: PhpArrayIndex res.expr (PhpInt idx), nextId: res.nextId }
          GetCtorField _ _ _ _ prop _ ->
            { stmts: res.stmts, expr: PhpPropertyAccess res.expr prop, nextId: res.nextId }
  where
  scalarFieldName = case _ of
    GetProp prop -> Just prop
    GetCtorField _ _ _ _ prop _ -> Just prop
    _ -> Nothing
  peelLocalName (TcoExpr _ syntax) = case syntax of
    Typed _ inner -> peelLocalName inner
    TypeApp inner _ -> peelLocalName inner
    Local ident level -> Just (localId ident level)
    _ -> Nothing

