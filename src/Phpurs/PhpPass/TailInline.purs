-- | A single, bounded pass over native functions. Public entry points remain intact.
module Phpurs.PhpPass.TailInline
  ( optimize
  , optimizePostClean
  , simplifyReturns
  , bodyBudget
  , callerBudget
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (all, any, foldl, foldMap)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.Budget as Budget
import Phpurs.PhpPass.TailInline.Proof
  ( flattenCall
  , leafNode
  , localNames
  , nodes
  , readNames
  , terminates
  )
import Phpurs.PhpPass.TailInline.Rewrite (compactCopies, rename, renameWithSubst)
import Phpurs.PhpPass.TailInline.Rewrite as Rewrite

-- Count expression nodes, not just statements; cap both each copied body and
-- the total added body/argument nodes per caller. No iterative expansion.
simplifyReturns :: Array PhpExpr -> Array PhpExpr
simplifyReturns = Rewrite.simplifyReturns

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
  , prefix :: String
  }

type InlineCtx =
  { namespace :: Array String
  , modulePrefix :: String
  , callerName :: String
  , indexed :: Map.Map String IndexedCandidate
  , simpleArgsOnly :: Boolean
  }

type VisitResult =
  { stmts :: Array PhpExpr
  , remaining :: Int
  , changed :: Boolean
  }

optimize :: PhpFile -> PhpFile
optimize = optimizeWith false

-- | Post-`BranchClean` pass: inlines leaf helpers unlocked by branch/ternary
-- | cleanup (including into `PhpPrivateFunction` callers) when all call-site
-- | arguments are simple pure atoms, avoiding code bloat on nested calls.
optimizePostClean :: PhpFile -> PhpFile
optimizePostClean = optimizeWith true

optimizeWith :: Boolean -> PhpFile -> PhpFile
optimizeWith postClean file =
  if Map.isEmpty candidates then file
  else
    let
      nextDecls = map (optimizeDecl postClean file.namespace modulePrefix candidates) file.decls
    in
      if Array.any _.changed nextDecls then file { decls = map _.decl nextDecls }
      else file
  where
  modulePrefix = String.joinWith "_" file.namespace <> "_"
  candidates = collectCandidates file.decls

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
        terminalNodes = Array.concatMap nodes terminal
        locals = Set.fromFoldable $ map _.name args <> Array.mapMaybe assignVar terminalNodes
        isLeaf = all leafNode terminalNodes && terminates terminal
          && all (flip Set.member locals) (foldMap readNames terminal)
        compact = if isLeaf then compactCopies terminal else terminal
        ns = Array.concatMap nodes compact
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
    if any (\v -> String.take (String.length attempt) v == attempt) names then freshPrefix names
      (n + 1)
    else attempt

-- Slots are shared between terminal sites of the same callee. No two
-- such invocations can overlap within this PHP activation.
indexCandidates :: String -> Map.Map String Candidate -> Map.Map String IndexedCandidate
indexCandidates prefix candidates = Map.fromFoldable $ Array.mapWithIndex
  ( \i (Tuple key value) -> Tuple key
      { args: value.args
      , body: value.body
      , assigned: value.assigned
      , cost: value.cost
      , prefix: prefix <> show i <> "_"
      }
  )
  (Map.toUnfoldable candidates :: Array (Tuple String Candidate))

optimizeDecl
  :: Boolean
  -> Array String
  -> String
  -> Map.Map String Candidate
  -> PhpDecl
  -> { decl :: PhpDecl, changed :: Boolean }
optimizeDecl postClean namespace modulePrefix candidates decl = case decl.expression of
  PhpNativeFunction name args ret body ->
    runInline PhpNativeFunction name args ret body
  PhpUncurriedFunction name args ret body ->
    runInline PhpUncurriedFunction name args ret body
  PhpPrivateFunction name args ret body | postClean ->
    runInline PhpPrivateFunction name args ret body
  _ -> { decl, changed: false }
  where
  runInline mk name args ret body =
    let
      names = map _.name args <> foldMap localNames body
      prefix = freshPrefix names 0
      ctx =
        { namespace
        , modulePrefix
        , callerName: name
        , indexed: indexCandidates prefix candidates
        , simpleArgsOnly: postClean
        }
      result = visitStmts ctx callerBudget (simplifyReturns body)
    in
      if result.changed then
        { decl: decl { expression = mk name args ret result.stmts }, changed: true }
      else { decl, changed: false }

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
  PhpSwitch s cs d -> visitSwitch ctx available s cs d
  _ -> unchanged available stmt

inlineReturn :: InlineCtx -> Int -> PhpExpr -> PhpExpr -> VisitResult
inlineReturn ctx available stmt call =
  let
    Tuple target actual = flattenCall call
    callee = targetName ctx.namespace ctx.modulePrefix target >>=
      (\key -> if key == ctx.callerName then Nothing else Map.lookup key ctx.indexed)
  in
    case callee of
      Just fn
        | Array.length actual == Array.length fn.args
        , fn.cost <= available
        , not ctx.simpleArgsOnly || all isSimpleTailArg actual ->
            let
              emitDirect = ctx.simpleArgsOnly
              bindStep acc (Tuple arg value) = case value of
                PhpVar _ | emitDirect && not (Set.member arg.name fn.assigned) ->
                  acc { subst = Map.insert arg.name value acc.subst }
                _ ->
                  acc { assigns = Array.snoc acc.assigns (PhpAssign (fn.prefix <> arg.name) value) }
              bound = foldl bindStep { assigns: [], subst: Map.empty } (Array.zip fn.args actual)
              inlinedBody =
                if Map.isEmpty bound.subst then map (rename fn.prefix) fn.body
                else map (renameWithSubst bound.subst fn.prefix) fn.body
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
