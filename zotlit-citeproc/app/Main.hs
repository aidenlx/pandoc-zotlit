{-# LANGUAGE GeneralizedNewtypeDeriving, CPP, OverloadedStrings, TemplateHaskell #-}
-- The two calls of ZotLit's engine.ts, made through the pandoc library.
-- Mirrors Text.Pandoc.App.convertWithOpts' for the options that engine.ts sets, without the Markdown reader: ZotLit reads
-- the citations and gives the blocks. The blocks of the answer are those of the pandoc program; the metadata is empty,
-- because engine.ts reads only the blocks.
#ifdef JSFFI
{-# LANGUAGE JavaScriptFFI #-}
#endif
module Main where
import qualified Control.Exception as E
import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import Data.FileEmbed (embedFile)
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Text (Text)
import qualified Data.Text.Encoding as TE
import Control.Monad (join)
import Control.Monad.State.Strict (StateT, evalStateT, get, put)
import Control.Monad.Except (MonadError, throwError)
import Text.Pandoc.Error (PandocError(..))
import Foreign
import Foreign.C
import Text.Collate.Lang (Lang (..), parseLang)
import qualified Citeproc as C
import Citeproc.Pandoc ()
import Data.IORef
import qualified Data.Sequence as Seq
import System.IO.Unsafe (unsafePerformIO)
import Text.Pandoc.Builder (Inlines, Many (..), setMeta)
import qualified Text.Pandoc.Builder as PB
import Text.Pandoc.Citeproc (processCitationsWith, referencesFromCslJson, referencesFromMeta)
import Text.Pandoc.Walk (query, walk)
import Text.Pandoc.Class
import Text.Pandoc.Definition
import Text.Pandoc.Logging
import Text.Pandoc.Options
import Text.Pandoc.Readers.CslJson (readCslJson)
import Text.Pandoc.Shared (tabFilter)
import Text.Pandoc.Translations (setTranslations)
import Data.Aeson (eitherDecodeStrict', encode)
import qualified Data.ByteString.Lazy as BL

#ifdef EXTERNAL
import Control.Applicative ((<|>))
import Data.Maybe (fromMaybe, isJust)
import Data.Aeson (object, (.=))
#endif

main :: IO ()
main = pure ()

type CallPtr = Ptr CChar
#ifdef SYNC
type Response = StablePtr (IO B.ByteString)
foreign export ccall "beginBibliography" renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
foreign export ccall "beginCitations" renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
#else
type Response = CallPtr
#ifdef JSFFI
foreign export javascript renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
foreign export javascript renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
#else
foreign export ccall renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
foreign export ccall renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
#endif
#endif

arg :: CallPtr -> Int -> IO (Maybe B.ByteString)
arg p n | n < 0 = pure Nothing
        | otherwise = Just <$> B.packCStringLen (p, n)

respond :: IO (IO B.ByteString) -> IO Response
#ifdef SYNC
-- Return to C after parsing. The next entry can use the optimized RTS
-- dispatch loop for formatting, just as a file retry does.
respond prepareRender = do
  result <- E.try prepareRender :: IO (Either E.SomeException (IO B.ByteString))
  newStablePtr (either E.throwIO id result)

foreign export ccall finishRender :: Response -> IO CallPtr
finishRender :: Response -> IO CallPtr
finishRender ref = do
  render <- deRefStablePtr ref
  freeStablePtr ref
  answer render
#else
respond = answer . join
#endif

-- One malloc'ed buffer: status (0 ok, 1 refused, 2 needs files), length, bytes.
answer :: IO B.ByteString -> IO CallPtr
answer act = do
  r <- E.try (act >>= E.evaluate)
  let (st, bs) = case r of
        Right b -> (0, b)
#ifdef EXTERNAL
        Left e | Just (Need keys) <- E.fromException e ->
          (2, BL.toStrict (encode [object ["kind" .= k, "name" .= n] | (k,n) <- keys]))
#endif
        Left e -> (1, TE.encodeUtf8 (T.pack ("ERROR: " <> E.displayException (e :: E.SomeException))))
  p <- mallocBytes (8 + B.length bs)
  poke (castPtr p) (st :: Word32)
  pokeByteOff p 4 (fromIntegral (B.length bs) :: Word32)
  BU.unsafeUseAsCStringLen bs $ \(s, n) -> copyBytes (p `plusPtr` 8) s n
  pure p

renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
renderBibliography ip il sp sl lp ll = respond $ do
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  convert style lang $ \st mblang _ -> do
    Pandoc meta _ <- readCslJson def . (: []) . (,) ("/stdin" :: FilePath) =<< source items
    pure (referenceList st mblang (referencesFromMeta meta))

references :: B.ByteString -> IO [C.Reference Inlines]
references items = keep lastReferences items $
    either (E.throwIO . E.ErrorCall) pure (referencesFromCslJson items) >>= \rs -> rs <$ E.evaluate (length rs)

-- | The first argument is the JSON of [Block]: for each citation a Para with one Cite, as the Markdown reader makes it. The
-- text of that Cite is not read; the text of a Cite inside a prefix or a suffix is, because citeproc formats only the outer
-- one. citationNoteNum counts the citations as the reader does: the note styles need it.
renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO Response
renderCitations bp bl ip il sp sl lp ll = respond $ do
  Just doc <- arg bp bl
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  refs <- references items
  blocks <- either (E.throwIO . E.ErrorCall) pure (eitherDecodeStrict' doc)
  convert style lang $ \st _ effective -> do
    let input = Pandoc (setMeta "suppress-bibliography" (MetaBool True) $ withLang effective mempty) blocks
        cited = query (\x -> case x of Cite cs _ -> Set.fromList (map citationId cs); _ -> mempty) input
        -- The list is dropped, but its sort keys decide the numbers and the year suffixes.
        st' = st { C.styleBibliography = (\l -> l { C.layoutElements = [] }) <$> C.styleBibliography st }
    Pandoc _ out <- processCitationsWith st' (filter ((`Set.member` cited) . C.unItemId . C.referenceId) refs) input
    pure out

source :: B.ByteString -> Render Text
source = fmap (tabFilter 4 . T.filter (/= '\r')) . toTextM "/stdin"

withLang :: Maybe Text -> Meta -> Meta
withLang = maybe id (setMeta "lang" . MetaString)

-- | Runs a call in the state that the pandoc program sets up, and writes the document that it gives.
convert :: Maybe B.ByteString -> Maybe Text -> (C.Style Inlines -> Maybe Lang -> Maybe Text -> Render [Block]) -> IO (IO B.ByteString)
convert style lang act = do
#ifdef EXTERNAL
  (st,effective) <- prepare style lang
#else
  let effective = lang
  st <- keep lastStyle style $ loadStyle style
#endif
  pure $ do
    blocks <- run $ do
      mblang <- case effective of
        Nothing -> Nothing <$ setTranslations (Lang "en" Nothing (Just "US") [] [] [])
        Just l -> case parseLang l of
          Left _ -> Nothing <$ report (InvalidLang l)
          Right l' -> Just l' <$ setTranslations l'
      act st mblang effective
    pure . BL.toStrict $ encode (Pandoc nullMeta blocks) <> "\n"

#ifdef EXTERNAL
type FileKey = (Text, Text)
type Files = [(FileKey, Maybe B.ByteString)]
data Need = Need [FileKey] deriving Show
instance E.Exception Need

pending :: IORef Files
pending = unsafePerformIO (newIORef [])
{-# NOINLINE pending #-}
lastLocale :: IORef (Maybe (Text, C.Locale))
lastLocale = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastLocale #-}

#if !defined(SYNC) && !defined(JSFFI)
foreign export ccall giveFile :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO ()
giveFile kp kl np nl tp tl = do
  k <- TE.decodeUtf8 <$> B.packCStringLen (kp,kl)
  n <- TE.decodeUtf8 <$> B.packCStringLen (np,nl)
  b <- arg tp tl
  modifyIORef' pending (((k,n),b):)
#endif

#ifdef JSFFI
foreign import javascript safe "await __exports.readFile($1,$2,$3,$4)" hostRead :: CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
#endif
#ifdef SYNC
foreign import ccall unsafe "zotlit_read" hostRead :: CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
#endif
fetch :: Files -> FileKey -> IO (Maybe B.ByteString)
fetch files key@(k,n) = case lookup key files of
  Just Nothing -> absent key
  Just b -> pure b
#if defined(SYNC) || defined(JSFFI)
  Nothing -> B.useAsCStringLen (TE.encodeUtf8 k) $ \(kp,kl) ->
    B.useAsCStringLen (TE.encodeUtf8 n) $ \(np,nl) -> do
      p <- hostRead kp kl np nl
      if p == nullPtr then absent key else E.bracket (pure p) free $ \ptr -> do
        len <- peek (castPtr ptr :: Ptr Word32)
        Just <$> B.packCStringLen (ptr `plusPtr` 4, fromIntegral len)
#else
  Nothing -> pure Nothing
#endif

getFile :: Files -> FileKey -> IO (Maybe Text)
getFile files key@(_,name) =
  fetch files key >>= traverse (run . toTextM (T.unpack name))

absent :: FileKey -> IO a
absent (k,n) = E.throwIO (E.ErrorCall (T.unpack ("Missing " <> k <> " file " <> n)))

localeName :: Maybe Lang -> Text
localeName lang = case lang of
  Nothing -> "en-US"
  Just l -> case filter (`elem` names) (code l : maybe [] (pure . code) (C.getPrimaryDialect l)) of
    n:_ -> n
    [] -> "en-US"
 where
  code l = langLanguage l <> maybe "" ("-" <>) (langRegion l)
  names = T.words "af-ZA ar bal-PK bg-BG brh-PK ca-AD cs-CZ cy-GB da-DK de-AT de-CH de-DE el-GR en-GB en-US es-CL es-ES es-MX et-EE eu fa-IR fi-FI fr-CA fr-FR gl-ES he-IL hi-IN hr-HR hu-HU hy-AM id-ID is-IS it-IT ja-JP km-KH ko-KR la lij-IT lt-LT lv-LV mn-MN ms-MY nb-NO nl-NL nn-NO pa-PK pl-PL pt-BR pt-PT ro-RO ru-RU sk-SK sl-SI sr-Cyrl-RS sr-Latn-RS sr-RS sv-SE th-TH tl-PH tr-TR uk-UA vi-VN zh-CN zh-TW"

tinyStyle :: Text
tinyStyle = "<style version=\"1.0\" class=\"in-text\"><citation><layout><text variable=\"title\"/></layout></citation><bibliography><layout><text variable=\"title\"/></layout></bibliography></style>"

prepare :: Maybe B.ByteString -> Maybe Text -> IO (C.Style Inlines, Maybe Text)
prepare style lang = do
  files <- atomicModifyIORef' pending (\fs -> ([],fs))
  let override = lang >>= either (const Nothing) Just . parseLang
      locale st = localeName (override <|> C.styleDefaultLocale (C.styleOptions st))
      installed st = case lang of
        Nothing -> st
        Just _ -> st { C.styleOptions = (C.styleOptions st) { C.styleDefaultLocale = override } }
      need file name = do
        held <- readIORef lastLocale
        E.throwIO (Need (file : [("locale",name) | fmap fst held /= Just name]))
      load = do
        xml <- case style of
          Just b -> run (toTextM "style.csl" b)
          Nothing -> getFile files ("style","default") >>= maybe
            (need ("style","default") (localeName override)) pure
        -- Parse a placeholder parent on a miss to recover the dependent default
        -- from parseStyle and request both resources in the same round.
        parent <- newIORef Nothing
        let resolve url = do
              mb <- getFile files ("style",url)
              writeIORef parent (Just (url, isJust mb))
              pure (fromMaybe tinyStyle mb)
        result <- C.parseStyle resolve xml
        st <- either (E.throwIO . PandocAppError . C.prettyCiteprocError) pure result
        mb <- readIORef parent
        case mb of
          Nothing -> pure (st,False)
          Just (url,False) -> need ("style",url) (locale (installed st))
          Just (_,True) -> pure (st,True)
  (raw,dependent) <- keep lastStyle style load
  -- ZotLit sets default-locale on installed parents, leaving the language
  -- argument empty. Passing that argument too changes Japanese collation.
  let st = if dependent then installed raw else raw
      name = locale st
  loc <- keep lastLocale name $ do
    let file = ("locale",name)
    xml <- getFile files file >>= maybe (E.throwIO (Need [file])) pure
    either (E.throwIO . PandocAppError . C.prettyCiteprocError) pure (C.parseLocale xml)
  pure (st { C.styleLocales = loc : C.styleLocales st }, if dependent then Nothing else lang)

#else
loadStyle :: Maybe B.ByteString -> IO (C.Style Inlines)
loadStyle style = run $ do
  xml <- case style of
    Nothing -> toTextM "" $(embedFile "../data/default.csl")
    Just b -> toTextM "style.csl" b
  result <- C.parseStyle (throwError . PandocResourceNotFound) xml
  either (throwError . PandocAppError . C.prettyCiteprocError) pure result

#endif
newtype Render a = Render (StateT CommonState (Either PandocError) a)
  deriving (Functor, Applicative, Monad, MonadError PandocError)

run :: Render a -> IO a
run action = let Render m = setVerbosity ERROR >> action
             in either E.throwIO pure $ evalStateT m def

unsupported :: Render a
unsupported = throwError (PandocAppError "Unavailable in citation renderer")

instance PandocMonad Render where
  getCommonState = Render get
  putCommonState = Render . put
  logOutput _ = pure ()
  lookupEnv _ = unsupported
  getCurrentTime = unsupported
  getCurrentTimeZone = unsupported
  newStdGen = unsupported
  newUniqueHash = unsupported
  openURL _ = unsupported
  readFileLazy _ = unsupported
  readFileStrict _ = unsupported
  readStdinStrict = unsupported
  glob _ = unsupported
  fileExists _ = unsupported
  getDataFileName _ = unsupported
  getModificationTime _ = unsupported

-- | The part of 'Text.Pandoc.Citeproc.processCitations' that makes the reference list of a document with no text.
referenceList :: C.Style Inlines -> Maybe Lang -> [C.Reference Inlines] -> [Block]
referenceList st mblang refs = walk unquoteSpan [ Div ("refs", classes, kvs) (PB.toList entries) | not (null entries) ]
 where
  quoteSpan (Quoted _ xs) = Span ("", ["csl-quoted"], []) xs
  quoteSpan x = x
  unquoteSpan (Span ("", ["csl-quoted"], []) xs) = Span nullAttr xs
  unquoteSpan x = x
  -- between the number and the text of an entry
  space ils = case Seq.viewl (unMany ils) of
    Span a@("", ["csl-left-margin"], []) xs Seq.:< rest
      | Just (Span ("", ["csl-right-inline"], []) _) <- Seq.lookup 0 rest
      , null xs || last xs /= Space -> Many (Span a (xs ++ [Space]) Seq.<| rest)
    _ -> ils
  sopts = C.styleOptions st
  result = C.citeproc C.defaultCiteprocOptions { C.linkCitations = False, C.linkBibliography = True } st mblang (map (walk quoteSpan) refs) []
  entries = mconcat [ PB.divWith ("ref-" <> i, ["csl-entry"], []) (PB.para (space o)) | (i, o) <- C.resultBibliography result ]
  kvs = [ ("entry-spacing", T.pack (show n)) | Just n <- [C.styleEntrySpacing sopts] ]
     ++ [ ("line-spacing", T.pack (show n)) | Just n <- [C.styleLineSpacing sopts], n > 1 ]
  classes = "references" : "csl-bib-body" : [ "hanging-indent" | C.styleHangingIndent sopts ]

-- | The style and the references of the last call, each with its text as the key. Both are immutable values.
#ifdef EXTERNAL
lastStyle :: IORef (Maybe (Maybe B.ByteString, (C.Style Inlines,Bool)))
#else
lastStyle :: IORef (Maybe (Maybe B.ByteString, C.Style Inlines))
#endif
lastStyle = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastStyle #-}
lastReferences :: IORef (Maybe (B.ByteString, [C.Reference Inlines]))
lastReferences = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastReferences #-}

keep :: Eq k => IORef (Maybe (k, v)) -> k -> IO v -> IO v
keep ref k make = readIORef ref >>= \held -> case held of
  Just (k', v) | k == k' -> pure v
  _ -> make >>= \v -> v <$ writeIORef ref (Just (k, v))

-- | Two small calls. They evaluate the constants that every call needs: reader tables, locale, collation.
foreign export ccall warmUp :: IO ()
warmUp :: IO ()
warmUp = do
  let items = $(embedFile "data/warm-up.json")
      cites = $(embedFile "data/warm-up-citations.json")
      with b g = BU.unsafeUseAsCStringLen b (uncurry g)
      none = -1
#ifdef EXTERNAL
#ifdef BAKED
  let style = $(embedFile "../data/default.csl")
      locale = $(embedFile "../dist-zotlit/citeproc-0.14.3/locales/en-US.xml")
#elif defined(FULL)
  let style = $(embedFile "data/warm-up.csl")
      locale = $(embedFile "../dist-zotlit/citeproc-0.14.3/locales/en-US.xml")
#else
  let style = TE.encodeUtf8 tinyStyle
      locale = "<locale xml:lang=\"en-US\"><terms><term name=\"and\">and</term></terms></locale>"
#endif
  writeIORef pending [(("style","default"), Just style),(("locale","en-US"), Just locale)]
#endif
#ifdef SYNC
  let discard result = result >>= finishRender >>= free
#else
  let discard result = result >>= free
#endif
  with items $ \ip il -> with cites $ \cp cl -> do
    discard $ renderBibliography ip il nullPtr none nullPtr none
    discard $ renderCitations cp cl ip il nullPtr none nullPtr none

#ifdef EXTERNAL
  writeIORef lastReferences Nothing
  writeIORef pending []
#if defined(BAKED) || defined(FULL)
  mapM_ (\b -> BU.unsafeUseAsCStringLen b $ \(p,n) -> fillBytes p 0 n) [style,locale]
#endif
#ifndef BAKED
  writeIORef lastStyle Nothing
  writeIORef lastLocale Nothing
#endif
#endif
