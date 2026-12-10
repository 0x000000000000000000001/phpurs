-- | Pure printer helpers: return annotations, captures, curry bodies and
-- | switch recognition. Nothing here prints a child expression.
module Phpurs.Printer.Support
  ( allReturnsNonCallable
  , module AstClosure
  , extractSwitch
  , flattenCalls
  , flattenUnaryCalls
  , isNonCallablePhpType
  , isScalarPhpType
  , printCall
  , printCaptures
  , printReturnType
  , replaceReturn
  , replaceReturnWithEnd
  , resolveContinues
  ) where

import Prelude

import Data.Array (concatMap, length)
import Data.Array as Array
import Data.Map as Map
import Data.Set as Set
import Phpurs.Printer.Context (PrinterContext, exactSuffix)
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..), isNothing)
import Data.String (joinWith, replaceAll, Pattern(..), Replacement(..), take, drop)
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..), directExactArityOffset, foreignValueArity)
import Phpurs.PhpAst.Traversal (mapBlocks)
import Phpurs.PhpAst.Traversal (containsClosure) as AstClosure
import Phpurs.Printer.Names (globalIdentifier, nativeName, printGlobal, safeName)

isScalarPhpType :: String -> Boolean
isScalarPhpType ty = ty == "int" || ty == "float" || ty == "string" || ty == "bool"

isNonCallablePhpType :: String -> Boolean
isNonCallablePhpType ty = isScalarPhpType ty || ty == "!noncallable"

-- | True when every `return` statement in `stmts` provably yields a PHP value
-- | that is not callable (scalar, ADT instance, record, array, null). Used to
-- | omit runtime over-application checks on functions and closures.
allReturnsNonCallable :: Array String -> Array PhpExpr -> Boolean
allReturnsNonCallable paramNames stmts =
  let
    params = Set.fromFoldable paramNames
    assignEntries =
      Map.toUnfoldable (buildAssignMap (collectAssigns stmts))
        :: Array (Tuple String (Array PhpExpr))
    fixSafe cur =
      let
        next = stepSafeVars params assignEntries cur
      in
        if next == cur then cur else fixSafe next
    safeVars = fixSafe Set.empty
    rets = collectReturns stmts
  in
    not (Array.null rets) && Array.all (isNonCallableExpr safeVars) rets

collectAssigns :: Array PhpExpr -> Array (Tuple String PhpExpr)
collectAssigns = concatMap go
  where
  go = case _ of
    PhpAssign v rhs -> [ Tuple v rhs ]
    PhpIf _ t e -> collectAssigns t <> collectAssigns e
    PhpWhile _ b -> collectAssigns b
    PhpTryCatch t _ c -> collectAssigns t <> collectAssigns c
    PhpSwitch _ cases def ->
      concatMap (\c -> collectAssigns c.stmts) cases <> maybeAssigns def
    _ -> []
  maybeAssigns = case _ of
    Just xs -> collectAssigns xs
    Nothing -> []

collectReturns :: Array PhpExpr -> Array PhpExpr
collectReturns = concatMap go
  where
  go = case _ of
    PhpReturn e -> [ e ]
    PhpIf _ t e -> collectReturns t <> collectReturns e
    PhpWhile _ b -> collectReturns b
    PhpTryCatch t _ c -> collectReturns t <> collectReturns c
    PhpSwitch _ cases def ->
      concatMap (\c -> collectReturns c.stmts) cases <> maybeRets def
    _ -> []
  maybeRets = case _ of
    Just xs -> collectReturns xs
    Nothing -> []

buildAssignMap :: Array (Tuple String PhpExpr) -> Map.Map String (Array PhpExpr)
buildAssignMap = foldl
  ( \acc (Tuple v rhs) ->
      case Map.lookup v acc of
        Just prev -> Map.insert v (Array.snoc prev rhs) acc
        Nothing -> Map.insert v [ rhs ] acc
  )
  Map.empty

isNonCallableExpr :: Set.Set String -> PhpExpr -> Boolean
isNonCallableExpr knownSafe = case _ of
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpNew _ _ -> true
  PhpClone _ -> true
  PhpAssocArray _ -> true
  PhpArray _ -> true
  PhpBinOp _ _ _ -> true
  PhpUnaryOp _ _ -> true
  PhpInstanceOf _ _ -> true
  PhpTernary _ t f -> isNonCallableExpr knownSafe t && isNonCallableExpr knownSafe f
  PhpMatch _ arms def ->
    Array.all (\a -> isNonCallableExpr knownSafe a.body) arms
      && isNonCallableExpr knownSafe def
  PhpRaw s -> not (isNothing (String.stripSuffix (Pattern "::$instance") s))
  PhpVar v -> Set.member v knownSafe
  _ -> false

stepSafeVars
  :: Set.Set String
  -> Array (Tuple String (Array PhpExpr))
  -> Set.Set String
  -> Set.Set String
stepSafeVars params assignEntries cur = foldl
  ( \acc (Tuple v rhss) ->
      if Set.member v params || Set.member v acc then acc
      else if Array.all (isNonCallableExpr cur) rhss then Set.insert v acc
      else acc
  )
  cur
  assignEntries

flattenUnaryCalls :: PhpExpr -> Tuple PhpExpr (Array PhpExpr)
flattenUnaryCalls (PhpCall fn args) | length args == 1 =
  let
    Tuple innerFn innerArgs = flattenUnaryCalls fn
  in
    Tuple innerFn (innerArgs <> args)
flattenUnaryCalls other = Tuple other []

flattenCalls :: PhpExpr -> Tuple PhpExpr (Array PhpExpr)
flattenCalls (PhpCall fn args) | length args > 0 =
  let
    Tuple innerFn innerArgs = flattenCalls fn
  in
    Tuple innerFn (innerArgs <> args)
flattenCalls other = Tuple other []

printReturnType :: String -> String
printReturnType retType =
  if retType == "mixed" || retType == "" || retType == "!noncallable" then ""
  else if retType == "\\Closure" then ": \\Closure"
  else ": " <> retType <> "|\\Closure"

-- | A loop can contribute a by-reference capture for the same variable that
-- | ordinary free-variable collection contributes by value. PHP rejects
-- | `use (&$x, $x)`, so keep one entry per base name and prefer the reference.
dedupeCaptures :: Array String -> Array String
dedupeCaptures = foldl step []
  where
  step acc name =
    let
      isRef = take 1 name == "&"
      base = captureBase name
    in
      case Array.findIndex (\existing -> captureBase existing == base) acc of
        Nothing -> Array.snoc acc name
        Just index ->
          if isRef then
            Array.mapWithIndex
              (\i existing -> if i == index && take 1 existing /= "&" then name else existing)
              acc
          else acc

  captureBase name = if take 1 name == "&" then drop 1 name else name

printCaptures :: Array String -> String
printCaptures [] = ""
printCaptures captures = " use (" <> joinWith ", " (map printCapture (dedupeCaptures captures)) <>
  ")"
  where
  printCapture name =
    if take 1 name == "&" then "&$" <> safeName (drop 1 name) else "$" <> safeName name

replaceReturn :: Array PhpExpr -> Array PhpExpr
replaceReturn = concatMap replaceExpr
  where
  replaceExpr :: PhpExpr -> Array PhpExpr
  replaceExpr (PhpReturn e) = [ PhpAssign "__res" e, PhpGoto "__end" ]
  replaceExpr other = [ mapBlocks replaceReturn other ]

replaceReturnWithEnd :: Array PhpExpr -> { stmts :: Array PhpExpr, needsEnd :: Boolean }
replaceReturnWithEnd stmts =
  let
    rewritten = case Array.unsnoc stmts of
      Just { init, last: PhpReturn e } ->
        Array.snoc (replaceReturn init) (PhpAssign "__res" e)
      _ -> replaceReturn stmts
  in
    { stmts: rewritten, needsEnd: hasGotoEnd rewritten }

hasGotoEnd :: Array PhpExpr -> Boolean
hasGotoEnd = Array.any go
  where
  go = case _ of
    PhpGoto "__end" -> true
    PhpIf _ t e -> hasGotoEnd t || hasGotoEnd e
    PhpWhile _ b -> hasGotoEnd b
    PhpTryCatch t _ c -> hasGotoEnd t || hasGotoEnd c
    PhpSwitch _ cases def ->
      Array.any (\c -> hasGotoEnd c.stmts) cases
        || case def of
          Just xs -> hasGotoEnd xs
          Nothing -> false
    _ -> false

-- | Recognize one subject tested against literal alternatives. Normalize it
-- | to PhpSwitch at the call site so explicit and inferred switches share their
-- | rendering and continue-level handling.
extractSwitch
  :: PhpExpr
  -> Maybe
       { subject :: PhpExpr
       , cases :: Array { val :: PhpExpr, body :: Array PhpExpr }
       , defaultBody :: Array PhpExpr
       }
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody [ PhpIf (PhpBoolean true) tDefault _ ])
  | isLiteral litExpr =
      Just { subject: subj, cases: [ { val: litExpr, body: tBody } ], defaultBody: tDefault }
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody [ eBody@(PhpIf _ _ _) ])
  | isLiteral litExpr =
      case extractSwitch eBody of
        Just rest ->
          if subj == rest.subject then
            Just
              { subject: subj
              , cases: [ { val: litExpr, body: tBody } ] <> rest.cases
              , defaultBody: rest.defaultBody
              }
          else Nothing
        Nothing -> Nothing
extractSwitch (PhpIf (PhpBinOp "===" subj litExpr) tBody eBodyArray) | isLiteral litExpr =
  Just { subject: subj, cases: [ { val: litExpr, body: tBody } ], defaultBody: eBodyArray }
extractSwitch _ = Nothing

isLiteral :: PhpExpr -> Boolean
isLiteral (PhpString _) = true
isLiteral (PhpInt _) = true
isLiteral (PhpNumber _) = true
isLiteral _ = false

resolveContinues :: String -> String
resolveContinues str = foldl replaceLevel withoutMarkers (Array.range 1 15)
  where
  withoutMarkers = replaceAll (Pattern "/*__LVL__*/") (Replacement "") str
  replaceLevel rendered depth = replaceAll
    (Pattern ("continue " <> joinWith "" (Array.replicate depth "I") <> ";"))
    (Replacement ("continue " <> show (depth + 1) <> ";"))
    rendered

type NativeCallTarget =
  { funcName :: String
  , arity :: Int
  , hasExact :: Boolean
  , splitExcess :: Boolean
  }

resolveNativeTarget :: PrinterContext -> PhpExpr -> Int -> Maybe NativeCallTarget
resolveNativeTarget ctx flatFn argCount = case flatFn of
  PhpGlobalVar mbMod ident ->
    let
      fullName = globalIdentifier mbMod ident
      idStr = safeName fullName
      funcName = nativeName mbMod ident
    in
      case Map.lookup idStr ctx.arities of
        Just rawArity
          | rawArity > 0 && argCount >= rawArity ->
              let
                isExact = Set.member idStr ctx.exacts
              in
                Just { funcName, arity: rawArity, hasExact: isExact, splitExcess: isExact }
          | rawArity <= -directExactArityOffset
              && argCount >= (-(rawArity) - directExactArityOffset) ->
              Just
                { funcName
                , arity: -(rawArity) - directExactArityOffset
                , hasExact: false
                , splitExcess: true
                }
          | rawArity < foreignValueArity
              && rawArity > -directExactArityOffset
              && argCount >= (-(rawArity) - 1) ->
              Just { funcName, arity: -(rawArity) - 1, hasExact: false, splitExcess: false }
        _ -> Nothing
  _ -> Nothing

printNativeCall :: (PhpExpr -> String) -> NativeCallTarget -> Array PhpExpr -> String
printNativeCall render { funcName, arity, hasExact, splitExcess } flatArgs =
  if splitExcess then
    let
      directArgs = Array.take arity flatArgs
      remainingArgs = Array.drop arity flatArgs
      callStr = funcName <> (if hasExact then exactSuffix else "") <> "("
        <> joinWith ", " (map render directArgs)
        <> ")"
    in
      if length remainingArgs > 0 then
        "(" <> callStr <> ")(" <> joinWith ", " (map render remainingArgs) <> ")"
      else
        callStr
  else
    funcName <> "(" <> joinWith ", " (map render flatArgs) <> ")"

printDynamicCall :: PrinterContext -> (PhpExpr -> String) -> PhpExpr -> Array PhpExpr -> String
printDynamicCall ctx render callee args = case callee of
  PhpGlobalVar mbMod ident ->
    "(" <> printGlobal ctx.arities mbMod ident <> ")("
      <> joinWith ", " (map render args)
      <> ")"
  PhpRaw raw -> raw <> "(" <> joinWith ", " (map render args) <> ")"
  abs -> "(" <> render abs <> ")(" <> joinWith ", " (map render args) <> ")"

printCall :: PrinterContext -> (PhpExpr -> String) -> PhpExpr -> String
printCall ctx render expr =
  let
    Tuple flatFn flatArgs = flattenCalls expr
  in
    case resolveNativeTarget ctx flatFn (length flatArgs) of
      Just target -> printNativeCall render target flatArgs
      Nothing ->
        if length flatArgs > 0 then
          printDynamicCall ctx render flatFn flatArgs
        else
          case expr of
            PhpCall callee args -> printDynamicCall ctx render callee args
            _ -> "/* ERROR: Impossible PhpCall match */"
