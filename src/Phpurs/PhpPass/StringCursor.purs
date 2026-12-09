-- | General PHP-AST string-slice cursor optimization for TCO loops consuming
-- | a `String` parameter exclusively via `Data.String.CodeUnits.{uncons, drop,
-- | countPrefix, length}`.
-- |
-- | On ASCII inputs (verified once at function entry via
-- | `phpurs_cu_is_ascii_prefix`), byte offsets equal UTF-16 code-unit offsets,
-- | allowing the loop to advance an integer cursor `$__sc_off` over the
-- | original string instead of copying suffixes via `substr` and re-scanning
-- | ASCII prefixes on every iteration (`O(N^2) -> O(N)`). Non-ASCII inputs fall
-- | through cleanly to the untouched UTF-16-exact loop.
module Phpurs.PhpPass.StringCursor (optimize) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children, mapChildren)
import Phpurs.Printer.Context (exactSuffix)
import Phpurs.Printer.Names (safeFuncName, safeName)

optimize :: PhpFile -> PhpFile
optimize file =
  let
    nsPrefix =
      if A.null file.namespace then "\\"
      else "\\" <> String.joinWith "\\" file.namespace <> "\\"
    modKeyPrefix =
      if A.null file.namespace then ""
      else String.joinWith "_" file.namespace <> "_"
    -- Map global key (e.g. `Mod_isIdentChar`) -> direct exact PHP function name
    -- when proven to be a 1-arg `PhpNativeFunction` in the current module.
    localUnaryFns = foldl
      ( \acc d -> case d.expression of
          PhpNativeFunction name args _ _
            | A.length args == 1
            , Map.lookup (safeName d.identifier) file.arities == Just 1 ->
                Map.insert d.identifier (nsPrefix <> safeFuncName name <> exactSuffix) acc
          _ -> acc
      )
      Map.empty
      file.decls
  in
    file { decls = map (optimizeDecl modKeyPrefix localUnaryFns) file.decls }

optimizeDecl :: String -> Map String String -> PhpDecl -> PhpDecl
optimizeDecl modKeyPrefix localUnaryFns decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    decl
      { expression = PhpNativeFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  PhpPrivateFunction name args ret body ->
    decl
      { expression = PhpPrivateFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  PhpUncurriedFunction name args ret body ->
    decl
      { expression = PhpUncurriedFunction name args ret
          (optimizeBody modKeyPrefix localUnaryFns args body)
      }
  _ -> decl

optimizeBody
  :: String
  -> Map String String
  -> Array { name :: String, type_ :: String }
  -> Array PhpExpr
  -> Array PhpExpr
optimizeBody modKeyPrefix localUnaryFns args body = case A.uncons body of
  Just { head: PhpLabel label, tail }
    | String.take 9 label == "tco_loop_"
    , not (any (hasLabel label) tail)
    , not (any hasTryCatch tail)
    , endsWithReturn tail ->
        let
          paramNames = A.mapMaybe
            (\a -> if a.type_ == "&" then Nothing else Just a.name)
            args
        in
          tryCursorOnParams modKeyPrefix localUnaryFns label paramNames body tail
  _ -> body

tryCursorOnParams
  :: String
  -> Map String String
  -> String
  -> Array String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Array PhpExpr
tryCursorOnParams modKeyPrefix localUnaryFns label paramNames origBody tail =
  case A.uncons paramNames of
    Nothing -> origBody
    Just { head: p, tail: restParams } ->
      case tryCursorParam modKeyPrefix localUnaryFns label p origBody tail of
        Just rewritten -> rewritten
        Nothing -> tryCursorOnParams modKeyPrefix localUnaryFns label restParams origBody tail

type UnconsLoopShape =
  { sVar :: String
  , resVar :: String
  , hVar :: String
  , tVar :: String
  , nothingStmts :: Array PhpExpr
  , bodyStmts :: Array PhpExpr
  , afterIf :: Array PhpExpr
  }

matchUnconsLoop :: String -> Array PhpExpr -> Maybe UnconsLoopShape
matchUnconsLoop param stmts = case A.uncons stmts of
  Just
    { head: PhpAssign sVar (PhpVar p)
    , tail: rest1
    } | p == param ->
    case A.uncons rest1 of
      Just
        { head: PhpAssign resVar PhpNull
        , tail: rest2
        } ->
        case A.uncons rest2 of
          Just
            { head: PhpIf (PhpBinOp "===" (PhpVar sCond) (PhpString "")) nothingStmts justStmts
            , tail: afterIf
            } | sCond == sVar ->
            case A.uncons justStmts of
              Just
                { head: PhpIf
                    ( PhpBinOp "<"
                        (PhpNamedCall "\\ord" [ PhpArrayIndex (PhpVar sOrd) (PhpInt 0) ])
                        (PhpInt asciiBound)
                    )
                    [ PhpAssign hVar (PhpArrayIndex (PhpVar sH) (PhpInt 0))
                    , PhpAssign tVar (PhpNamedCall "\\substr" [ PhpVar sT, PhpInt 1 ])
                    ]
                    _fallbackStmts
                , tail: bodyStmts
                }
                | asciiBound == Budget.asciiLimit && sOrd == sVar && sH == sVar && sT == sVar ->
                    Just { sVar, resVar, hVar, tVar, nothingStmts, bodyStmts, afterIf }
              _ -> Nothing
          _ -> Nothing
      _ -> Nothing
  _ -> Nothing

tryCursorParam
  :: String
  -> Map String String
  -> String
  -> String
  -> Array PhpExpr
  -> Array PhpExpr
  -> Maybe (Array PhpExpr)
tryCursorParam modKeyPrefix localUnaryFns label p origBody tail = do
  shape <- matchUnconsLoop p tail
  -- `p` and `sVar` must not be read in `nothingStmts` or `afterIf`, nor captured by closures,
  -- nor read in `bodyStmts` (except as the LHS of valid TCO assignments to `p`).
  if
    mentionsVar shape.sVar shape.nothingStmts
      || mentionsVar shape.sVar shape.bodyStmts
      || mentionsVar shape.sVar shape.afterIf
      || mentionsVar p shape.nothingStmts
      || mentionsVar p shape.afterIf
      || mentionsVar shape.tVar shape.nothingStmts
      || mentionsVar shape.tVar shape.afterIf
      || hasClosureMentioning (Set.fromFoldable [ p, shape.sVar, shape.tVar ]) shape.bodyStmts then
    Nothing
  else
    let
      offVar = "__sc_off_" <> p
      lenVar = "__sc_len_" <> p
      -- Collect temporary variables holding `tVar` or `phpurs_cu_drop(tVar, n)` that are
      -- ONLY used as the RHS of `$p = $tmp` right before a TCO jump.
      stagingInfo = analyzeCursorBody p shape.tVar shape.bodyStmts
    in
      if not stagingInfo.valid || not stagingInfo.hasTailJump then Nothing
      else
        let
          rewrittenBody = rewriteCursorStmts modKeyPrefix localUnaryFns p offVar lenVar shape.tVar
            stagingInfo.dropStages
            stagingInfo.copyStages
            shape.bodyStmts
          asciiLoopBody =
            [ PhpLabel label
            , PhpAssign shape.resVar PhpNull
            , PhpIf (PhpBinOp ">=" (PhpVar offVar) (PhpVar lenVar))
                shape.nothingStmts
                ( [ PhpAssign shape.hVar (PhpArrayIndex (PhpVar p) (PhpVar offVar)) ]
                    <> rewrittenBody
                )
            ] <> shape.afterIf
          suffixedAscii = suffixLabels "_sc_ascii" asciiLoopBody
          asciiGuard = PhpBinOp "||"
            (PhpBinOp "===" (PhpVar lenVar) (PhpInt 0))
            ( PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_is_ascii_prefix"
                [ PhpVar p, PhpVar lenVar ]
            )
          fastPath =
            [ PhpAssign lenVar (PhpNamedCall "\\strlen" [ PhpVar p ])
            , PhpIf asciiGuard
                ([ PhpAssign offVar (PhpInt 0) ] <> suffixedAscii)
                []
            ]
        in
          Just (fastPath <> origBody)

type CursorAnalysis =
  { valid :: Boolean
  , hasTailJump :: Boolean
  , copyStages :: Set String
  , dropStages :: Map String PhpExpr
  }

analyzeCursorBody :: String -> String -> Array PhpExpr -> CursorAnalysis
analyzeCursorBody p tVar stmts =
  let
    init = collectStages stmts
      { copyStages: Set.empty, dropStages: Map.empty, stageNames: Set.empty }
    -- Every staging var must be assigned once, never read outside `$p = $stage`,
    -- and every assignment to `p` must read a known stage or `tVar` or `drop(tVar, n)`.
    stageReadsOk = all
      ( \st -> countVarAssigns st stmts == 1 && countVarReads st stmts == 1 &&
          allStageReadsAreAssignToP p st stmts
      )
      (A.fromFoldable init.stageNames)
    checked = validateStmts p tVar init.copyStages init.dropStages stmts
      { valid: stageReadsOk, hasTailJump: false }
  in
    { valid: checked.valid
    , hasTailJump: checked.hasTailJump
    , copyStages: init.copyStages
    , dropStages: init.dropStages
    }
  where
  collectStages arr acc = foldl collectStmt acc arr

  collectStmt acc = case _ of
    PhpAssign lhs (PhpVar rhs)
      | rhs == tVar && lhs /= p && not (Set.member lhs acc.stageNames) ->
          acc
            { copyStages = Set.insert lhs acc.copyStages
            , stageNames = Set.insert lhs acc.stageNames
            }
    PhpAssign lhs (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_drop" [ PhpVar s, nExpr ])
      | s == tVar && lhs /= p && not (Set.member lhs acc.stageNames)
      , not (mentionsVarInExpr p nExpr) && not (mentionsVarInExpr tVar nExpr) ->
          acc
            { dropStages = Map.insert lhs nExpr acc.dropStages
            , stageNames = Set.insert lhs acc.stageNames
            }
    PhpIf _ t e -> collectStages e (collectStages t acc)
    PhpWhile _ b -> collectStages b acc
    PhpSwitch _ cases def ->
      let
        acc' = foldl (\a c -> collectStages c.stmts a) acc cases
      in
        case def of
          Just d -> collectStages d acc'
          Nothing -> acc'
    _ -> acc

  allStageReadsAreAssignToP targetP stage = all goStmt
    where
    goStmt = case _ of
      PhpAssign lhs (PhpVar v) | v == stage -> lhs == targetP
      PhpAssign _ rhs -> not (mentionsVarInExpr stage rhs)
      PhpIf c t e -> not (mentionsVarInExpr stage c) && all goStmt t && all goStmt e
      PhpWhile c b -> not (mentionsVarInExpr stage c) && all goStmt b
      PhpSwitch s cases def ->
        not (mentionsVarInExpr stage s)
          && all (\c -> all goStmt c.stmts) cases
          &&
            ( case def of
                Just d -> all goStmt d
                Nothing -> true
            )
      other -> not (mentionsVarInExpr stage other)

  validateStmts targetP targetT copyStages dropStages arr st =
    foldl (validateStmt targetP targetT copyStages dropStages) st arr

  validateStmt targetP targetT copyStages dropStages st stmt =
    if not st.valid then st
    else case stmt of
      PhpAssign lhs rhs | lhs == targetP ->
        case rhs of
          PhpVar v | v == targetT || Set.member v copyStages || Map.member v dropStages ->
            st { hasTailJump = true }
          PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_drop" [ PhpVar s, nExpr ]
            | s == targetT
            , not (mentionsVarInExpr targetP nExpr)
            , not (mentionsVarInExpr targetT nExpr) ->
                st { hasTailJump = true }
          _ -> st { valid = false }
      PhpAssign lhs _ | Set.member lhs copyStages || Map.member lhs dropStages ->
        st
      PhpAssign _
        (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_count_prefix" [ predE, PhpVar s ])
        | s == targetT ->
            if mentionsVarInExpr targetP predE || mentionsVarInExpr targetT predE then
              st { valid = false }
            else st
      PhpAssign _ rhs ->
        if exprOnlySafeCursorUses targetP targetT rhs then st else st { valid = false }
      PhpIf cond t e ->
        if not (exprOnlySafeCursorUses targetP targetT cond) then st { valid = false }
        else
          let
            st1 = validateStmts targetP targetT copyStages dropStages t st
          in
            validateStmts targetP targetT copyStages dropStages e st1
      PhpWhile cond b ->
        if not (exprOnlySafeCursorUses targetP targetT cond) then st { valid = false }
        else validateStmts targetP targetT copyStages dropStages b st
      PhpSwitch subj cases def ->
        if not (exprOnlySafeCursorUses targetP targetT subj) then st { valid = false }
        else
          let
            st1 = foldl (\a c -> validateStmts targetP targetT copyStages dropStages c.stmts a) st
              cases
          in
            case def of
              Just d -> validateStmts targetP targetT copyStages dropStages d st1
              Nothing -> st1
      PhpReturn e ->
        if exprOnlySafeCursorUses targetP targetT e then st else st { valid = false }
      PhpGoto _ -> st
      PhpLabel _ -> st
      other ->
        if exprOnlySafeCursorUses targetP targetT other then st else st { valid = false }

  exprOnlySafeCursorUses :: String -> String -> PhpExpr -> Boolean
  exprOnlySafeCursorUses targetP targetT = go
    where
    go = case _ of
      PhpVar v -> v /= targetP && v /= targetT
      PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_length" [ PhpVar s ]
        | s == targetT -> true
      PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_char_at" [ PhpVar s, iExpr ]
        | s == targetT
        , isAtomicIdx iExpr -> go iExpr
      other -> all go (children other)

  isAtomicIdx = case _ of
    PhpInt _ -> true
    PhpVar _ -> true
    _ -> false

rewriteCursorStmts
  :: String
  -> Map String String
  -> String
  -> String
  -> String
  -> String
  -> Map String PhpExpr
  -> Set String
  -> Array PhpExpr
  -> Array PhpExpr
rewriteCursorStmts modKeyPrefix localUnaryFns p offVar lenVar tVar dropStages copyStages = goArr
  where
  tailOff = PhpBinOp "+" (PhpVar offVar) (PhpInt 1)

  globalKeyOf = case _ of
    PhpGlobalSlot k -> Just k
    PhpGlobalVar (Just ns) name -> Just (String.joinWith "_" ns <> "_" <> name)
    PhpGlobalVar Nothing name -> Just (modKeyPrefix <> name)
    _ -> Nothing

  -- Map a local variable name -> direct exact PHP function name when initialized via
  -- `$v = $GLOBALS['Mod_fn']` and `Mod_fn` is a known 1-arg module-local function.
  goArr :: Array PhpExpr -> Array PhpExpr
  goArr arr = (foldl stepStmt { out: [], predAliases: Map.empty } arr).out

  stepStmt acc stmt = case stmt of
    PhpAssign lhs rhs | Just gKey <- globalKeyOf rhs ->
      let
        aliases' = case Map.lookup gKey localUnaryFns of
          Just directFn -> Map.insert lhs directFn acc.predAliases
          Nothing -> Map.delete lhs acc.predAliases
      in
        { out: A.snoc acc.out stmt, predAliases: aliases' }

    PhpAssign lhs _ | Set.member lhs copyStages -> acc

    PhpAssign lhs _ | Map.member lhs dropStages ->
      case Map.lookup lhs dropStages of
        Just nExpr ->
          let
            nExpr' = rewriteExpr nExpr
            dVar = "__sc_d_" <> lhs
            nextExpr = PhpTernary
              (PhpBinOp "<=" (PhpVar dVar) (PhpInt 0))
              tailOff
              (PhpBinOp "+" tailOff (PhpVar dVar))
            clamp = PhpIf (PhpBinOp ">" (PhpVar lhs) (PhpVar lenVar))
              [ PhpAssign lhs (PhpVar lenVar) ]
              []
          in
            acc
              { out = acc.out <> [ PhpAssign dVar nExpr', PhpAssign lhs nextExpr, clamp ]
              , predAliases = Map.delete lhs acc.predAliases
              }
        Nothing -> acc

    PhpAssign lhs (PhpVar v) | lhs == p && v == tVar ->
      acc { out = A.snoc acc.out (PhpAssign offVar tailOff) }

    PhpAssign lhs (PhpVar v) | lhs == p && Set.member v copyStages ->
      acc { out = A.snoc acc.out (PhpAssign offVar tailOff) }

    PhpAssign lhs (PhpVar v) | lhs == p && Map.member v dropStages ->
      acc { out = A.snoc acc.out (PhpAssign offVar (PhpVar v)) }

    PhpAssign lhs (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_drop" [ PhpVar s, nExpr ])
      | lhs == p && s == tVar ->
          let
            nExpr' = rewriteExpr nExpr
            dVar = "__sc_d_" <> offVar
            nextExpr = PhpTernary
              (PhpBinOp "<=" (PhpVar dVar) (PhpInt 0))
              tailOff
              (PhpBinOp "+" tailOff (PhpVar dVar))
            clamp = PhpIf (PhpBinOp ">" (PhpVar offVar) (PhpVar lenVar))
              [ PhpAssign offVar (PhpVar lenVar) ]
              []
          in
            acc { out = acc.out <> [ PhpAssign dVar nExpr', PhpAssign offVar nextExpr, clamp ] }

    PhpAssign lhs
      (PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_count_prefix" [ predE, PhpVar s ])
      | s == tVar ->
          let
            kVar = "__sc_k_" <> lhs
            baseVar = "__sc_b_" <> lhs
            charAtK = PhpArrayIndex (PhpVar p) (PhpVar kVar)
            directCall = case predE of
              PhpVar pv -> Map.lookup pv acc.predAliases
              other -> globalKeyOf other >>= \gKey -> Map.lookup gKey localUnaryFns
            Tuple bindPred predTest = case directCall of
              Just directFn ->
                Tuple [] (PhpNamedCall directFn [ charAtK ])
              Nothing ->
                let
                  pVar = "__sc_p_" <> lhs
                in
                  Tuple [ PhpAssign pVar (rewriteExpr predE) ]
                    (PhpCall (PhpVar pVar) [ charAtK ])
            loopStmts =
              bindPred
                <>
                  [ PhpAssign baseVar tailOff
                  , PhpAssign kVar (PhpVar baseVar)
                  , PhpWhile
                      (PhpBinOp "&&" (PhpBinOp "<" (PhpVar kVar) (PhpVar lenVar)) predTest)
                      [ PhpAssign kVar (PhpBinOp "+" (PhpVar kVar) (PhpInt 1)) ]
                  , PhpAssign lhs (PhpBinOp "-" (PhpVar kVar) (PhpVar baseVar))
                  ]
          in
            acc
              { out = acc.out <> loopStmts
              , predAliases = Map.delete lhs acc.predAliases
              }

    PhpIf cond t e ->
      acc
        { out = A.snoc acc.out
            (PhpIf (rewriteExpr cond) (goArrWith acc.predAliases t) (goArrWith acc.predAliases e))
        }

    PhpWhile cond b ->
      acc { out = A.snoc acc.out (PhpWhile (rewriteExpr cond) (goArrWith acc.predAliases b)) }

    PhpSwitch subj cases def ->
      acc
        { out = A.snoc acc.out
            ( PhpSwitch (rewriteExpr subj)
                (map (\c -> c { stmts = goArrWith acc.predAliases c.stmts }) cases)
                (map (goArrWith acc.predAliases) def)
            )
        }

    PhpAssign lhs rhs ->
      acc
        { out = A.snoc acc.out (PhpAssign lhs (rewriteExpr rhs))
        , predAliases = Map.delete lhs acc.predAliases
        }

    other -> acc { out = A.snoc acc.out (rewriteExpr other) }

  goArrWith aliases arr = (foldl stepStmt { out: [], predAliases: aliases } arr).out

  rewriteExpr = case _ of
    PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_length" [ PhpVar s ] | s == tVar ->
      PhpBinOp "-" (PhpVar lenVar) tailOff
    PhpNamedCall "\\Data\\String\\CodeUnits\\phpurs_cu_char_at" [ PhpVar s, iExpr ] | s == tVar ->
      let
        i' = rewriteExpr iExpr
        absIdx = PhpBinOp "+" tailOff i'
      in
        PhpTernary
          (PhpBinOp "&&" (PhpBinOp ">=" i' (PhpInt 0)) (PhpBinOp "<" absIdx (PhpVar lenVar)))
          (PhpArrayIndex (PhpVar p) absIdx)
          PhpNull
    other -> mapChildren rewriteExpr other

suffixLabels :: String -> Array PhpExpr -> Array PhpExpr
suffixLabels suffix = map go
  where
  go = case _ of
    PhpLabel l -> PhpLabel (l <> suffix)
    PhpGoto l -> PhpGoto (l <> suffix)
    PhpFunction caps args ret body -> PhpFunction caps args ret body
    PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret body
    other -> mapChildren go other

endsWithReturn :: Array PhpExpr -> Boolean
endsWithReturn stmts = case A.last stmts of
  Just (PhpReturn _) -> true
  _ -> false

hasLabel :: String -> PhpExpr -> Boolean
hasLabel target = case _ of
  PhpLabel l -> l == target
  other -> any (hasLabel target) (children other)

hasTryCatch :: PhpExpr -> Boolean
hasTryCatch = case _ of
  PhpTryCatch _ _ _ -> true
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  other -> any hasTryCatch (children other)

mentionsVar :: String -> Array PhpExpr -> Boolean
mentionsVar target = any (mentionsVarInExpr target)

mentionsVarInExpr :: String -> PhpExpr -> Boolean
mentionsVarInExpr target = go
  where
  go = case _ of
    PhpVar v -> v == target
    PhpAssign lhs rhs -> lhs == target || go rhs
    PhpFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpCompactFunction caps _ _ body ->
      any (\c -> c == target || c == ("&" <> target)) caps || any go body
    PhpRaw s -> String.contains (String.Pattern ("$" <> target)) s
    other -> any go (children other)

countVarAssigns :: String -> Array PhpExpr -> Int
countVarAssigns target = foldl (\acc e -> acc + go e) 0
  where
  go = case _ of
    PhpAssign lhs rhs -> (if lhs == target then 1 else 0) + go rhs
    PhpFunction _ _ _ _ -> 0
    PhpCompactFunction _ _ _ _ -> 0
    other -> foldl (\a e -> a + go e) 0 (children other)

countVarReads :: String -> Array PhpExpr -> Int
countVarReads target = foldl (\acc e -> acc + go e) 0
  where
  go = case _ of
    PhpVar v -> if v == target then 1 else 0
    PhpAssign _ rhs -> go rhs
    PhpFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\a e -> a + go e) 0 body
    PhpCompactFunction caps _ _ body ->
      (if any (\c -> c == target || c == ("&" <> target)) caps then 1 else 0)
        + foldl (\a e -> a + go e) 0 body
    other -> foldl (\a e -> a + go e) 0 (children other)

hasClosureMentioning :: Set String -> Array PhpExpr -> Boolean
hasClosureMentioning vars = any go
  where
  go = case _ of
    PhpFunction caps _ _ body ->
      any (\c -> Set.member c vars || Set.member (stripRef c) vars) caps
        || any (\v -> mentionsVar v body) (A.fromFoldable vars)
    PhpCompactFunction caps _ _ body ->
      any (\c -> Set.member c vars || Set.member (stripRef c) vars) caps
        || any (\v -> mentionsVar v body) (A.fromFoldable vars)
    other -> any go (children other)

  stripRef s = case String.stripPrefix (String.Pattern "&") s of
    Just rest -> rest
    Nothing -> s
