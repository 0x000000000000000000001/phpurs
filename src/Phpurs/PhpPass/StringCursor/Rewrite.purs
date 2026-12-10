-- | Statement and expression rewriting for the ASCII fast-path loop emitted by
-- | `Phpurs.PhpPass.StringCursor`.
module Phpurs.PhpPass.StringCursor.Rewrite
  ( RewriteCtx
  , rewriteCursorStmts
  , suffixLabels
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.StringCursor.Analyze
  ( allocFreshOrDefault
  , cuCharAtHelper
  , cuCountPrefixHelper
  , cuDropHelper
  , cuLengthHelper
  )

type RewriteCtx =
  { modKeyPrefix :: String
  , localUnaryFns :: Map String String
  , param :: String
  , offVar :: String
  , lenVar :: String
  , tVar :: String
  , dropStages :: Map String PhpExpr
  , copyStages :: Set String
  , usedVars :: Set String
  }

type RewriteAcc =
  { out :: Array PhpExpr
  , predAliases :: Map String String
  }

tailOffOf :: RewriteCtx -> PhpExpr
tailOffOf ctx = PhpBinOp "+" (PhpVar ctx.offVar) (PhpInt 1)

globalKeyOf :: String -> PhpExpr -> Maybe String
globalKeyOf modKeyPrefix = case _ of
  PhpGlobalSlot k -> Just k
  PhpGlobalVar (Just ns) name -> Just (String.joinWith "_" ns <> "_" <> name)
  PhpGlobalVar Nothing name -> Just (modKeyPrefix <> name)
  _ -> Nothing

-- | Rewrite cursor loop statements, tracking `$v = $GLOBALS['Mod_fn']` aliases
-- | to direct exact PHP functions for `countPrefix` predicates.
rewriteCursorStmts :: RewriteCtx -> Array PhpExpr -> Array PhpExpr
rewriteCursorStmts ctx = goArrWith ctx Map.empty

goArrWith :: RewriteCtx -> Map String String -> Array PhpExpr -> Array PhpExpr
goArrWith ctx aliases arr = (foldl (stepStmt ctx) { out: [], predAliases: aliases } arr).out

stepStmt :: RewriteCtx -> RewriteAcc -> PhpExpr -> RewriteAcc
stepStmt ctx acc stmt = case stmt of
  PhpAssign lhs rhs -> stepAssign ctx acc stmt lhs rhs
  PhpIf cond t e ->
    acc
      { out = A.snoc acc.out
          ( PhpIf (rewriteExpr ctx cond) (goArrWith ctx acc.predAliases t)
              (goArrWith ctx acc.predAliases e)
          )
      }
  PhpWhile cond b ->
    acc { out = A.snoc acc.out (PhpWhile (rewriteExpr ctx cond) (goArrWith ctx acc.predAliases b)) }
  PhpSwitch subj cases def ->
    acc
      { out = A.snoc acc.out
          ( PhpSwitch (rewriteExpr ctx subj)
              (map (\c -> c { stmts = goArrWith ctx acc.predAliases c.stmts }) cases)
              (map (goArrWith ctx acc.predAliases) def)
          )
      }
  other -> acc { out = A.snoc acc.out (rewriteExpr ctx other) }

stepAssign :: RewriteCtx -> RewriteAcc -> PhpExpr -> String -> PhpExpr -> RewriteAcc
stepAssign ctx acc stmt lhs rhs
  | Just gKey <- globalKeyOf ctx.modKeyPrefix rhs =
      let
        aliases' = case Map.lookup gKey ctx.localUnaryFns of
          Just directFn -> Map.insert lhs directFn acc.predAliases
          Nothing -> Map.delete lhs acc.predAliases
      in
        { out: A.snoc acc.out stmt, predAliases: aliases' }
  | Set.member lhs ctx.copyStages = acc
  | Just nExpr <- Map.lookup lhs ctx.dropStages =
      acc
        { out = acc.out <> emitDropStmts ctx lhs nExpr
        , predAliases = Map.delete lhs acc.predAliases
        }
  | otherwise = case rhs of
      PhpVar v | lhs == ctx.param && (v == ctx.tVar || Set.member v ctx.copyStages) ->
        acc { out = A.snoc acc.out (PhpAssign ctx.offVar (tailOffOf ctx)) }
      PhpVar v | lhs == ctx.param && Map.member v ctx.dropStages ->
        acc { out = A.snoc acc.out (PhpAssign ctx.offVar (PhpVar v)) }
      PhpNamedCall fn [ PhpVar s, nExpr ]
        | fn == cuDropHelper && lhs == ctx.param && s == ctx.tVar ->
            acc { out = acc.out <> emitDropStmts ctx ctx.offVar nExpr }
      PhpNamedCall fn [ predE, PhpVar s ]
        | fn == cuCountPrefixHelper && s == ctx.tVar ->
            acc
              { out = acc.out <> emitCountPrefix ctx acc.predAliases lhs predE
              , predAliases = Map.delete lhs acc.predAliases
              }
      _ ->
        acc
          { out = A.snoc acc.out (PhpAssign lhs (rewriteExpr ctx rhs))
          , predAliases = Map.delete lhs acc.predAliases
          }

emitDropStmts :: RewriteCtx -> String -> PhpExpr -> Array PhpExpr
emitDropStmts ctx targetVar nExpr =
  let
    tailOff = tailOffOf ctx
    nExpr' = rewriteExpr ctx nExpr
    dVar = allocFreshOrDefault ctx.usedVars ("__sc_d_" <> targetVar)
    nextExpr = PhpTernary
      (PhpBinOp "<=" (PhpVar dVar) (PhpInt 0))
      tailOff
      (PhpBinOp "+" tailOff (PhpVar dVar))
    clamp = PhpIf (PhpBinOp ">" (PhpVar targetVar) (PhpVar ctx.lenVar))
      [ PhpAssign targetVar (PhpVar ctx.lenVar) ]
      []
  in
    [ PhpAssign dVar nExpr', PhpAssign targetVar nextExpr, clamp ]

emitCountPrefix :: RewriteCtx -> Map String String -> String -> PhpExpr -> Array PhpExpr
emitCountPrefix ctx predAliases lhs predE =
  let
    tailOff = tailOffOf ctx
    kVar = allocFreshOrDefault ctx.usedVars ("__sc_k_" <> lhs)
    used1 = Set.insert kVar ctx.usedVars
    baseVar = allocFreshOrDefault used1 ("__sc_b_" <> lhs)
    used2 = Set.insert baseVar used1
    charAtK = PhpArrayIndex (PhpVar ctx.param) (PhpVar kVar)
    directCall = case predE of
      PhpVar pv -> Map.lookup pv predAliases
      other -> globalKeyOf ctx.modKeyPrefix other >>= \gKey -> Map.lookup gKey ctx.localUnaryFns
    Tuple bindPred predTest = case directCall of
      Just directFn -> Tuple [] (PhpNamedCall directFn [ charAtK ])
      Nothing ->
        let
          pVar = allocFreshOrDefault used2 ("__sc_p_" <> lhs)
        in
          Tuple [ PhpAssign pVar (rewriteExpr ctx predE) ]
            (PhpCall (PhpVar pVar) [ charAtK ])
  in
    bindPred
      <>
        [ PhpAssign baseVar tailOff
        , PhpAssign kVar (PhpVar baseVar)
        , PhpWhile
            (PhpBinOp "&&" (PhpBinOp "<" (PhpVar kVar) (PhpVar ctx.lenVar)) predTest)
            [ PhpAssign kVar (PhpBinOp "+" (PhpVar kVar) (PhpInt 1)) ]
        , PhpAssign lhs (PhpBinOp "-" (PhpVar kVar) (PhpVar baseVar))
        ]

rewriteExpr :: RewriteCtx -> PhpExpr -> PhpExpr
rewriteExpr ctx = go
  where
  tailOff = tailOffOf ctx
  go = case _ of
    PhpNamedCall fn [ PhpVar s ] | fn == cuLengthHelper && s == ctx.tVar ->
      PhpBinOp "-" (PhpVar ctx.lenVar) tailOff
    PhpNamedCall fn [ PhpVar s, iExpr ]
      | fn == cuCharAtHelper && s == ctx.tVar ->
          let
            i' = go iExpr
            absIdx = PhpBinOp "+" tailOff i'
          in
            PhpTernary
              ( PhpBinOp "&&" (PhpBinOp ">=" i' (PhpInt 0))
                  (PhpBinOp "<" absIdx (PhpVar ctx.lenVar))
              )
              (PhpArrayIndex (PhpVar ctx.param) absIdx)
              PhpNull
    other -> mapChildren go other

suffixLabels :: String -> Array PhpExpr -> Array PhpExpr
suffixLabels suffix = map go
  where
  go = case _ of
    PhpLabel l -> PhpLabel (l <> suffix)
    PhpGoto l -> PhpGoto (l <> suffix)
    fn@(PhpFunction _ _ _ _) -> fn
    fn@(PhpCompactFunction _ _ _ _) -> fn
    other -> mapChildren go other
