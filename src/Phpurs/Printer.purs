-- | Public PHP printer facade.
module Phpurs.Printer
  ( genCurry
  , printExpr
  , printPhpFile
  , safeFuncName
  , safeName
  ) where

import Data.Map (Map)
import Phpurs.PhpAst (PhpExpr, PhpFile, PhpParam)
import Phpurs.Printer.Expr as Expr
import Phpurs.Printer.File as File
import Phpurs.Printer.Names as Names

genCurry
  :: Map String Int
  -> Array PhpParam
  -> String
  -> Array String
  -> Array PhpExpr
  -> String
genCurry = Expr.genCurry

printExpr :: Map String Int -> PhpExpr -> String
printExpr = Expr.printExpr

printPhpFile :: Boolean -> String -> Map String Int -> PhpFile -> String
printPhpFile = File.printPhpFile

safeFuncName :: String -> String
safeFuncName = Names.safeFuncName

safeName :: String -> String
safeName = Names.safeName
