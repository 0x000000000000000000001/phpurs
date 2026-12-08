module Main where

foreign import data Effect :: Type -> Type
data Unit = Unit

type Profile =
  { name :: String
  , version :: Int
  }

foreign import empty :: Profile
foreign import renameProfile :: Profile -> String -> Int -> Profile
foreign import add :: Int -> Int -> Int
foreign import printSummary :: Profile -> Profile -> Int -> Effect Unit

main :: Effect Unit
main =
  let
    updated = renameProfile empty "phpurs-php8" 2
    total = add 20 22
  in
    printSummary empty updated total
