-- | Bounded single-pass terminal-call inlining over untyped leaf functions.
-- |
-- | Two entry points serve distinct pipeline phases:
-- |   - `optimize`: runs early before `hidePrivateWorker`, collecting candidates
-- |     from `PhpNativeFunction` / `PhpUncurriedFunction` with untyped first
-- |     parameter and return, and inlining into native/uncurried callers.
-- |   - `optimizePostClean`: runs after `BranchClean`, additionally admitting
-- |     `PhpPrivateFunction` callers when every call-site argument is a pure
-- |     atom (preventing code bloat while enabling zero-copy parameter substitution).
-- |
-- | Invariants: candidates must be leaf (no calls, loops, or closures), must
-- | unconditionally terminate (`Proof.terminates`), and fit `bodyBudget`; total
-- | added nodes per caller are bounded by `callerBudget`. Public entry points
-- | remain intact.
module Phpurs.PhpPass.TailInline
  ( optimize
  , optimizePostClean
  , optimizePostCleanChanged
  , simplifyReturns
  , bodyBudget
  , callerBudget
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (all, any, foldl, foldMap)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Analysis (flattenCalls, localNodes)
import Phpurs.PhpAst.Traversal (anyLocalChild)
import Phpurs.PhpPass.TailInline.Proof
  ( leafNode
  , localNames
  , readNameSet
  , terminates
  )
import Phpurs.PhpPass.TailInline.Rewrite as Rewrite

simplifyReturns :: Array PhpExpr -> Array PhpExpr
simplifyReturns = Rewrite.simplifyReturns

-- | Count expression nodes, not just statements; cap both each copied body and
-- | the total added body/argument nodes per caller. No iterative expansion.
bodyBudget :: Int
bodyBudget = Budget.inlineBody

callerBudget :: Int
callerBudget = Budget.inlineCaller

-- Candidates containing closures are excluded; callers' closures keep their
-- own locals and returns. Only the name scans below explicitly enter them.

assignVar :: PhpExpr -> Maybe String
assignVar (PhpAssign v _) = Just v
assignVar _ = Nothing

type Candidate =
  { args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , assigned :: Set.Set String
  , cost :: Int
  }

type IndexedCandidate =
  { args :: Array { name :: String, type_ :: String }
  , body :: Array PhpExpr
  , assigned :: Set.Set String
  , cost :: Int
  , id :: Int
  }

type InlineCtx =
  { namespace :: Array String
  , modulePrefix :: String
  , callerName :: String
  , basePrefix :: String
  , indexed :: Map.Map String IndexedCandidate
  , simpleArgsOnly :: Boolean
  }

type VisitResult =
  { stmts :: Array PhpExpr
  , remaining :: Int
  , changed :: Boolean
  }

optimize :: PhpFile -> PhpFile
optimize file = case optimizeTracked false file of
  Nothing -> file
  Just res -> res.file

-- | Post-`BranchClean` pass: inlines leaf helpers unlocked by branch/ternary
-- | cleanup (including into `PhpPrivateFunction` callers) when all call-site
-- | arguments are simple pure atoms, avoiding code bloat on nested calls.
optimizePostClean :: PhpFile -> PhpFile
optimizePostClean file = case optimizeTracked true file of
  Nothing -> file
  Just res -> res.file

-- | Post-`BranchClean` pass returning the updated file and per-declaration
-- | change mask when at least one declaration was rewritten.
optimizePostCleanChanged :: PhpFile -> Maybe { file :: PhpFile, changed :: Array Boolean }
optimizePostCleanChanged = optimizeTracked true

optimizeTracked :: Boolean -> PhpFile -> Maybe { file :: PhpFile, changed :: Array Boolean }
optimizeTracked postClean file =
  if Map.isEmpty indexed then Nothing
  else
    let
      nextDecls = map (optimizeDecl postClean file.namespace modulePrefix indexed) file.decls
    in
      if Array.any _.changed nextDecls then
        Just { file: file { decls = map _.decl nextDecls }, changed: map _.changed nextDecls }
      else Nothing
  where
  modulePrefix = String.joinWith "_" file.namespace <> "_"
  indexed = indexCandidates (collectCandidates file.decls)

noCheck :: String -> Boolean
noCheck t = t == "" || t == "mixed"

collectCandidates :: Array PhpDecl -> Map.Map String Candidate
collectCandidates decls = Map.fromFoldable $ Array.mapMaybe candidateOf decls

candidateOf :: PhpDecl -> Maybe (Tuple String Candidate)
candidateOf d = case d.expression of
  PhpNativeFunction name args ret body -> checkCandidate name args ret body
  PhpUncurriedFunction name args ret body -> checkCandidate name args ret body
  _ -> Nothing
  where
  checkCandidate name args ret body = case Array.head args of
    Just first | noCheck first.type_ && noCheck ret ->
      let
        terminal = simplifyReturns body
        terminalNodes = Array.concatMap localNodes terminal
        locals = Set.fromFoldable $ map _.name args <> Array.mapMaybe assignVar terminalNodes
        isLeaf = all leafNode terminalNodes && terminates terminal
          && Set.subset (readNameSet terminal) locals
        compact = if isLeaf then Rewrite.compactCopies terminal else terminal
        ns = Array.concatMap localNodes compact
      in
        if isLeaf && Array.length ns <= bodyBudget then Just
          ( Tuple name
              { args
              , body: compact
              , assigned: Set.fromFoldable (Array.mapMaybe assignVar ns)
              , cost: Array.length ns + 2 * Array.length args
              }
          )
        else Nothing
    _ -> Nothing

targetName :: Array String -> String -> PhpExpr -> Maybe String
targetName namespace modulePrefix = case _ of
  PhpGlobalVar (Just mod) ident | mod == namespace -> Just (modulePrefix <> ident)
  PhpGlobalVar Nothing ident -> Just ident
  _ -> Nothing

freshPrefix :: Array String -> Int -> String
freshPrefix names n =
  let
    attempt = "__phpurs_inline_" <> show n <> "_"
  in
    if any (\v -> isJust (String.stripPrefix (Pattern attempt) v)) names then
      freshPrefix names (n + 1)
    else attempt

-- Slots are shared between terminal sites of the same callee. No two
-- such invocations can overlap within this PHP activation.
indexCandidates :: Map.Map String Candidate -> Map.Map String IndexedCandidate
indexCandidates candidates = Map.fromFoldable $ Array.mapWithIndex
  ( \i (Tuple key value) -> Tuple key
      { args: value.args
      , body: value.body
      , assigned: value.assigned
      , cost: value.cost
      , id: i
      }
  )
  (Map.toUnfoldable candidates :: Array (Tuple String Candidate))

optimizeDecl
  :: Boolean
  -> Array String
  -> String
  -> Map.Map String IndexedCandidate
  -> PhpDecl
  -> { decl :: PhpDecl, changed :: Boolean }
optimizeDecl postClean namespace modulePrefix indexed decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    runInline PhpNativeFunction name args ret body
  PhpUncurriedFunction name args ret body ->
    runInline PhpUncurriedFunction name args ret body
  PhpPrivateFunction name args ret body | postClean ->
    runInline PhpPrivateFunction name args ret body
  _ -> { decl, changed: false }
  where
  runInline mk name args ret body =
    if not (bodyMentionsCandidate namespace modulePrefix name indexed body) then
      { decl, changed: false }
    else
      let
        names = map _.name args <> foldMap localNames body
        basePrefix = freshPrefix names 0
        ctx =
          { namespace
          , modulePrefix
          , callerName: name
          , basePrefix
          , indexed
          , simpleArgsOnly: postClean
          }
        result = visitStmts ctx callerBudget (simplifyReturns body)
      in
        if result.changed then
          { decl: decl { expression = mk name args ret result.stmts }, changed: true }
        else { decl, changed: false }

bodyMentionsCandidate
  :: Array String
  -> String
  -> String
  -> Map.Map String IndexedCandidate
  -> Array PhpExpr
  -> Boolean
bodyMentionsCandidate namespace modulePrefix callerName indexed = any go
  where
  go = case _ of
    PhpGlobalVar (Just mod) ident | mod == namespace ->
      let
        key = modulePrefix <> ident
      in
        key /= callerName && Map.member key indexed
    PhpGlobalVar Nothing ident ->
      ident /= callerName && Map.member ident indexed
    other -> anyLocalChild go other

unchanged :: Int -> PhpExpr -> VisitResult
unchanged available stmt = { stmts: [ stmt ], remaining: available, changed: false }

visitStmts :: InlineCtx -> Int -> Array PhpExpr -> VisitResult
visitStmts ctx budget = foldl step { stmts: [], remaining: budget, changed: false }
  where
  step acc stmt =
    let
      res = visitStmt ctx acc.remaining stmt
    in
      { stmts: acc.stmts <> res.stmts
      , remaining: res.remaining
      , changed: acc.changed || res.changed
      }

visitStmt :: InlineCtx -> Int -> PhpExpr -> VisitResult
visitStmt ctx available stmt = case stmt of
  PhpReturn call -> inlineReturn ctx available stmt call
  PhpIf c t e ->
    let
      a = visitStmts ctx available t
      b = visitStmts ctx a.remaining e
    in
      { stmts: [ PhpIf c a.stmts b.stmts ]
      , remaining: b.remaining
      , changed: a.changed || b.changed
      }
  PhpWhile c b ->
    let
      r = visitStmts ctx available b
    in
      { stmts: [ PhpWhile c r.stmts ], remaining: r.remaining, changed: r.changed }
  PhpTryCatch tryB errVar catchB ->
    let
      a = visitStmts ctx available tryB
      b = visitStmts ctx a.remaining catchB
    in
      { stmts: [ PhpTryCatch a.stmts errVar b.stmts ]
      , remaining: b.remaining
      , changed: a.changed || b.changed
      }
  PhpSwitch s cs d -> visitSwitch ctx available s cs d
  _ -> unchanged available stmt

inlineReturn :: InlineCtx -> Int -> PhpExpr -> PhpExpr -> VisitResult
inlineReturn ctx available stmt call =
  let
    Tuple target actual = flattenCalls call
    callee = targetName ctx.namespace ctx.modulePrefix target >>=
      (\key -> if key == ctx.callerName then Nothing else Map.lookup key ctx.indexed)
  in
    case callee of
      Just fn
        | Array.length actual == Array.length fn.args
        , fn.cost <= available
        , not ctx.simpleArgsOnly || all isSimpleTailArg actual ->
            let
              fnPrefix = ctx.basePrefix <> show fn.id <> "_"
              emitDirect = ctx.simpleArgsOnly
              bindStep acc (Tuple arg value) = case value of
                PhpVar _ | emitDirect && not (Set.member arg.name fn.assigned) ->
                  acc { subst = Map.insert arg.name value acc.subst }
                _ ->
                  acc { assigns = Array.snoc acc.assigns (PhpAssign (fnPrefix <> arg.name) value) }
              bound = foldl bindStep { assigns: [], subst: Map.empty } (Array.zip fn.args actual)
              inlinedBody =
                if Map.isEmpty bound.subst then map (Rewrite.rename fnPrefix) fn.body
                else map (Rewrite.renameWithSubst bound.subst fnPrefix) fn.body
            in
              { stmts: bound.assigns <> inlinedBody
              , remaining: available - fn.cost
              , changed: true
              }
      _ -> unchanged available stmt

isSimpleTailArg :: PhpExpr -> Boolean
isSimpleTailArg = case _ of
  PhpVar _ -> true
  PhpInt _ -> true
  PhpNumber _ -> true
  PhpString _ -> true
  PhpBoolean _ -> true
  PhpNull -> true
  PhpPropertyAccess base _ -> isSimpleTailArg base
  PhpRecordAccess base _ -> isSimpleTailArg base
  _ -> false

visitSwitch
  :: InlineCtx
  -> Int
  -> PhpExpr
  -> Array { matchCases :: Array PhpExpr, stmts :: Array PhpExpr }
  -> Maybe (Array PhpExpr)
  -> VisitResult
visitSwitch ctx available s cs d =
  let
    cases = foldl
      ( \acc c ->
          let
            r = visitStmts ctx acc.remaining c.stmts
          in
            { cases: Array.snoc acc.cases (c { stmts = r.stmts })
            , remaining: r.remaining
            , changed: acc.changed || r.changed
            }
      )
      { cases: [], remaining: available, changed: false }
      cs
    def = visitStmts ctx cases.remaining (fromMaybe [] d)
  in
    { stmts: [ PhpSwitch s cases.cases (map (const def.stmts) d) ]
    , remaining: def.remaining
    , changed: cases.changed || def.changed
    }
