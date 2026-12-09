-- | Shared AST helpers, runtime class names, and argument utilities for loop
-- | lowering across `ArrayLoops`, `EffectLoops`, and `PureLoops`.
module Phpurs.CodeGen.Loops.Common
  ( OneArgAbs
  , TwoArgAbs
  , applyExtraArgs
  , countTcoLevel
  , doneClass
  , failMsgStmt
  , failedPatternMatchStmt
  , flattenAnyCall
  , isLocalTco
  , isQualified
  , justClass
  , leftClass
  , loopClass
  , matchOneArgAbs
  , matchTwoArgAbs
  , nothingClass
  , nothingInstance
  , peelTco
  , rightClass
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext, TranslationResult)
import Phpurs.CodeGen.Expr.Support (Translate, translateValues)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

type OneArgAbs =
  { pId :: Maybe Ident
  , pLvl :: Level
  , body :: TcoExpr
  }

type TwoArgAbs =
  { p1Id :: Maybe Ident
  , p1Lvl :: Level
  , p2Id :: Maybe Ident
  , p2Lvl :: Level
  , body :: TcoExpr
  }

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

failedPatternMatchStmt :: PhpExpr
failedPatternMatchStmt =
  PhpThrow (PhpRaw "\"Failed pattern match at \" . __FILE__ . \":\" . __LINE__")

failMsgStmt :: String -> PhpExpr
failMsgStmt msg =
  PhpThrow (PhpRaw ("\"" <> msg <> " at \" . __FILE__ . \":\" . __LINE__"))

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

matchOneArgAbs :: TcoExpr -> Maybe OneArgAbs
matchOneArgAbs expr = case peelTco expr of
  Abs params body -> case NEA.toArray params of
    [ Tuple pId pLvl ] -> Just { pId, pLvl, body }
    _ -> Nothing
  UncurriedAbs [ Tuple pId pLvl ] body -> Just { pId, pLvl, body }
  _ -> Nothing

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

isLocalTco :: Level -> TcoExpr -> Boolean
isLocalTco target expr = case peelTco expr of
  Local _ l -> l == target
  _ -> false

isQualified :: String -> String -> TcoExpr -> Boolean
isQualified modName ident expr = case peelTco expr of
  Var (Qualified (Just (ModuleName m)) (Ident n)) -> m == modName && n == ident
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
