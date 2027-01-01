{-# LANGUAGE GeneralizedNewtypeDeriving, OverloadedStrings, TemplateHaskell #-}
-- The calls of ZotLit's engine.ts, made through the pandoc library.
-- Mirrors Text.Pandoc.App.convertWithOpts' for the options that engine.ts sets, without the Markdown reader: ZotLit reads
-- the citations and gives the blocks. The blocks of the answer are those of the pandoc program; the metadata is empty,
-- because engine.ts reads only the blocks.
module Main where
import qualified Control.Exception as E
import Control.Monad (guard, when)
import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import Data.FileEmbed (embedFile)
import qualified Data.Foldable as F
import qualified Data.Map as M
import qualified Data.Set as Set
import qualified Data.Text as T
import Data.Text (Text)
import qualified Data.Text.Encoding as TE
import Control.Monad.Except (MonadError, throwError)
import Control.Monad.State.Strict (StateT, evalStateT, get, put)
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
import Text.Pandoc.Citeproc
  (getCitations, getCiteprocLang, insertCitations, otherIds, prepareReferences,
   processCitationsWith, referencesFromCslJson, referencesFromMeta, removeQuoteSpan)
import Text.Pandoc.Walk (query, walk)
import Text.Pandoc.Class
import Text.Pandoc.Definition
import Text.Pandoc.Error (PandocError (..))
import Text.Pandoc.Logging
import Text.Pandoc.Options
import Text.Pandoc.Readers.CslJson (readCslJson)
import Text.Pandoc.Shared (tabFilter)
import Text.Pandoc.Translations (setTranslations)
import Data.Aeson (eitherDecodeStrict', encode)
import qualified Data.ByteString.Lazy as BL

main :: IO ()
main = pure ()

type CallPtr = Ptr CChar
foreign export ccall renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
foreign export ccall renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> Int -> IO CallPtr

arg :: CallPtr -> Int -> IO (Maybe B.ByteString)
arg p n | n < 0 = pure Nothing
        | otherwise = Just <$> B.packCStringLen (p, n)

-- | One malloc'ed buffer: status (u32, 0 = ok), length (u32), bytes.
respond :: IO B.ByteString -> IO CallPtr
respond act = do
  r <- E.try (act >>= E.evaluate)
  let (st, bs) = case r of
        Right b -> (0, b)
        Left e -> (1, TE.encodeUtf8 (T.pack ("ERROR: " <> E.displayException (e :: E.SomeException))))
  p <- mallocBytes (8 + B.length bs)
  poke (castPtr p) (st :: Word32)
  pokeByteOff p 4 (fromIntegral (B.length bs) :: Word32)
  BU.unsafeUseAsCStringLen bs $ \(s, n) -> copyBytes (p `plusPtr` 8) s n
  pure p

renderBibliography :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
renderBibliography ip il sp sl lp ll = respond $ do
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  convert style lang $ \st mblang -> do
    Pandoc meta _ <- readCslJson def . (: []) . (,) ("/stdin" :: FilePath) =<< source items
    pure (referenceList st mblang (referencesFromMeta meta))

data ListMode = NoList | FullList | EntryOrder

-- | The first argument is the JSON of [Block]: for each citation a Para with one Cite, as the Markdown reader makes it. The
-- text of that Cite is not read; the text of a Cite inside a prefix or a suffix is, because citeproc formats only the outer
-- one. citationNoteNum counts the citations as the reader does: the note styles need it.
-- The last argument chooses what follows the citations, at the end of the answer in a Div with the id "refs": nothing (0),
-- the reference list of the same citeproc call (1), or the entry Divs of that list, of which only the ids and their order mean something (2).
renderCitations :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> Int -> IO CallPtr
renderCitations bp bl ip il sp sl lp ll mode = respond $ do
  listMode <- case mode of
    0 -> pure NoList
    1 -> pure FullList
    2 -> pure EntryOrder
    _ -> E.throwIO (E.ErrorCall ("Invalid reference list mode: " <> show mode))
  Just doc <- arg bp bl
  Just items <- arg ip il
  style <- arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  refs <- keep lastReferences items $
    decodeRefs items >>= \rs -> rs <$ E.evaluate (length rs)
  blocks <- decodeBlocks doc
  convert style lang $ \st _ -> do
    let meta = withLang lang mempty
        emptyEntries = st { C.styleBibliography = (\l -> l { C.layoutElements = [] }) <$> C.styleBibliography st }
        (style', meta') = case listMode of
          NoList -> (emptyEntries, setMeta "suppress-bibliography" (MetaBool True) meta)
          FullList -> (st, meta)
          EntryOrder -> (emptyEntries, meta)
        input = Pandoc meta' blocks
    Pandoc _ out <- processCitationsWith style' (citedReferences input refs) input
    pure out

citedReferences :: Pandoc -> [C.Reference Inlines] -> [C.Reference Inlines]
citedReferences input = filter ((`Set.member` cited) . C.unItemId . C.referenceId)
 where
  cited = query ids input
  ids (Cite cs _) = Set.fromList (map citationId cs)
  ids _ = mempty

-- One open note per module. The first splice renders the initial document.
data Session = Session
  { sStyle :: C.Style Inlines
  , sLocale :: C.Locale
  , sEngine :: C.Session Inlines
  , sRefs :: [C.Reference Inlines]
  , sOther :: M.Map Text C.ItemId
  , sBlocks :: !(Seq.Seq Block)
  , sAnswers :: !(Seq.Seq Answer)
  }

data Answer = Answer
  { groups :: [C.Citation Inlines]
  , inlines :: [Inline]
  , position :: !Int
  , serials :: Maybe [Int]
  }

session :: IORef (Maybe Session)
session = unsafePerformIO (newIORef Nothing)
{-# NOINLINE session #-}

saveSession :: Session -> IO ()
saveSession s = s `seq` writeIORef session (Just s)

foreign export ccall openSession ::
  CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int -> IO CallPtr
foreign export ccall editSession ::
  Int -> Int -> CallPtr -> Int -> CallPtr -> Int -> Int -> IO CallPtr

decodeBlocks :: B.ByteString -> IO [Block]
decodeBlocks = either (E.throwIO . E.ErrorCall) pure . eitherDecodeStrict'

decodeRefs :: B.ByteString -> IO [C.Reference Inlines]
decodeRefs = either (E.throwIO . E.ErrorCall) pure . referencesFromCslJson

openSession :: CallPtr -> Int -> CallPtr -> Int -> CallPtr -> Int
            -> CallPtr -> Int -> IO CallPtr
openSession bp bl ip il sp sl lp ll = respond $ do
  writeIORef session Nothing
  Just doc <- arg bp bl
  Just items <- arg ip il
  st <- parsedStyle =<< arg sp sl
  lang <- fmap TE.decodeUtf8 <$> arg lp ll
  mblang <- run (getCiteprocLang (withLang lang mempty))
  blocks <- decodeBlocks doc
  refs <- prepareReferences <$> decodeRefs items
  let opts = C.defaultCiteprocOptions { C.linkCitations = False
                                      , C.linkBibliography = True }
      s = Session st (C.mergeLocales mblang st) (C.startSession opts st mblang)
                  refs M.empty (Seq.fromList blocks) Seq.empty
  saveSession s
  pure "{}"

editSession :: Int -> Int -> CallPtr -> Int -> CallPtr -> Int -> Int -> IO CallPtr
editSession at out bp bl ip il shift = respond $ do
  s <- maybe (E.throwIO (E.ErrorCall "No open citation session")) pure
       =<< readIORef session
  let size = Seq.length (sBlocks s)
  when (at < 0 || at > size || out < 0 || out > size - at) $
    E.throwIO (E.ErrorCall "Invalid citation range")
  inserted <- maybe (pure []) decodeBlocks =<< arg bp bl
  added <- maybe (pure []) decodeRefs =<< arg ip il
  let (next, changes) = case (out, shift, inserted, added) of
        (1, 0, [b], []) | Just a <- localEdit s at b ->
          (s { sBlocks = Seq.update at b (sBlocks s)
             , sAnswers = Seq.update at a (sAnswers s) }, [(at, inlines a)])
        _ -> fullEdit s at out shift inserted (prepareReferences added)
  bytes <- E.evaluate (BL.toStrict (encode changes))
  saveSession next
  pure bytes

citations :: Session -> Block -> [C.Citation Inlines]
citations s b = getCitations (sLocale s) (sOther s) (Pandoc nullMeta [b])

formatted :: Session -> Block -> [Inlines] -> [Inline]
formatted s b values =
  case walk removeQuoteSpan $
       insertCitations (sStyle s) (sLocale s) values (Pandoc nullMeta [b]) of
    Pandoc _ [Para [Cite _ ils]] -> ils
    Pandoc _ [Para ils] -> ils
    _ -> error "Expected a citation paragraph"

-- Only the next group can inspect this locator to decide ibid. A change
-- of work, note number, prefix, suffix or citation mode needs a full pass.
localEdit :: Session -> Int -> Block -> Maybe Answer
localEdit s at b = do
  old <- Seq.lookup at (sAnswers s)
  Para [Cite before _] <- Seq.lookup at (sBlocks s)
  Para [Cite after _] <- pure b
  -- Two source IDs can resolve to the same work through other-ids.
  guard (map citationId before == map citationId after)
  [a] <- pure (groups old)
  [c] <- pure (citations s b)
  if a == c then pure old else do
    [i] <- pure (C.citationItems a)
    [j] <- pure (C.citationItems c)
    let changed = i { C.citationItemLabel = C.citationItemLabel j
                    , C.citationItemLocator = C.citationItemLocator j }
        adjacent = [C.citationItemId k
                   | Just next <- [Seq.lookup (at + 1) (sAnswers s)]
                   , g <- groups next, k <- C.citationItems g]
    guard (a { C.citationItems = [changed] } == c)
    guard (C.citationItemId i `notElem` adjacent)
    value <- C.replay (sEngine s) (position old) c
    pure (Answer [c] (formatted s b [value]) (position old) Nothing)

fullEdit :: Session -> Int -> Int -> Int -> [Block] -> [C.Reference Inlines]
         -> (Session, [(Int, [Inline])])
fullEdit s at out shift inserted added =
  (next { sEngine = engine, sAnswers = Seq.fromList answers }, changes)
 where
  (before, rest) = Seq.splitAt at (sBlocks s)
  later = Seq.drop out rest
  blocks = before Seq.>< Seq.fromList inserted Seq.><
           (if shift == 0 then later else fmap (walk renumber) later)
  renumber (Cite cs ils) = Cite (map bump cs) ils
  renumber x = x
  bump c = c { citationNoteNum = citationNoteNum c + shift }
  updates = M.fromList [(C.referenceId r, r) | r <- added]
  known = Set.fromList (map C.referenceId (sRefs s))
  refs | null added = sRefs s
       | otherwise = [M.findWithDefault r (C.referenceId r) updates | r <- sRefs s]
                   ++ filter ((`Set.notMember` known) . C.referenceId) added
  bs = F.toList blocks
  used = citedReferences (Pandoc nullMeta bs) refs
  next = s { sBlocks = blocks, sRefs = refs, sOther = otherIds used
           , sAnswers = Seq.empty }
  -- Align the old answers with the host splice. An inserted slot needs
  -- an answer even if its text is identical to the deleted text.
  previous = map Just (F.toList (sAnswers s))
  aligned = take at previous ++ replicate (length inserted) Nothing
            ++ drop (at + out) previous ++ repeat Nothing
  reuse = shift == 0 && sOther next == sOther s
  parse _ (Just old) | reuse = groups old
  parse b _ = citations next b
  placed = zipWith parse bs aligned
  (results, engine) = C.renderCitations used (concat placed) (sEngine s)
  answers = collect 1 (zip3 bs placed aligned) results
  collect _ [] _ = []
  collect n ((b, cs, old):xs) rs =
    let count = length cs
        (here, more) = splitAt count rs
        ids = map fst here
        text = case old of
          Just a | serials a == Just ids -> inlines a
          _ -> formatted next b (map snd here)
    in Answer cs text n (Just ids) : collect (n + count) xs more
  changes = [(n, inlines a) | (n, a, old) <- zip3 [0..] answers aligned
                             , Just (inlines a) /= fmap inlines old]

source :: B.ByteString -> Render Text
source = fmap (tabFilter 4 . T.filter (/= '\r')) . toTextM "/stdin"

withLang :: Maybe Text -> Meta -> Meta
withLang = maybe id (setMeta "lang" . MetaString)

convert :: Maybe B.ByteString -> Maybe Text -> (C.Style Inlines -> Maybe Lang -> Render [Block]) -> IO B.ByteString
convert style lang act = do
  st <- parsedStyle style
  blocks <- run $ do
    mblang <- case lang of
      Nothing -> Nothing <$ setTranslations (Lang "en" Nothing (Just "US") [] [] [])
      Just l -> case parseLang l of
        Left _ -> Nothing <$ report (InvalidLang l)
        Right l' -> Just l' <$ setTranslations l'
    act st mblang
  pure . BL.toStrict $ encode (Pandoc nullMeta blocks) <> "\n"

parsedStyle :: Maybe B.ByteString -> IO (C.Style Inlines)
parsedStyle style = keep lastStyle style . run $ do
  xml <- maybe (toTextM "" $(embedFile "../data/default.csl")) (toTextM "style.csl") style
  either (throwError . PandocAppError . C.prettyCiteprocError) pure =<< C.parseStyle (throwError . PandocResourceNotFound) xml

-- | PandocPure would link a file tree, and getStyle would link fetchItem, with the code for URLs, zip files, MIME types and globs.
newtype Render a = Render (StateT CommonState (Either PandocError) a)
  deriving (Functor, Applicative, Monad, MonadError PandocError)

run :: Render a -> IO a
run act = let Render m = setVerbosity ERROR >> act in either E.throwIO pure (evalStateT m def)

instance PandocMonad Render where
  getCommonState = Render get
  putCommonState = Render . put
  logOutput _ = pure ()
  lookupEnv _ = noInput
  getCurrentTime = noInput
  getCurrentTimeZone = noInput
  newStdGen = noInput
  newUniqueHash = noInput
  openURL _ = noInput
  readFileLazy _ = noInput
  readFileStrict _ = noInput
  readStdinStrict = noInput
  glob _ = noInput
  fileExists _ = noInput
  getDataFileName _ = noInput
  getModificationTime _ = noInput

noInput :: Render a
noInput = throwError (PandocAppError "The citation module reads no files")

-- | The part of 'Text.Pandoc.Citeproc.processCitations' that makes the reference list of a document with no text.
referenceList :: C.Style Inlines -> Maybe Lang -> [C.Reference Inlines] -> [Block]
referenceList st mblang refs = walk removeQuoteSpan [ Div ("refs", classes, kvs) (PB.toList entries) | not (null entries) ]
 where
  -- between the number and the text of an entry
  space ils = case Seq.viewl (unMany ils) of
    Span a@("", ["csl-left-margin"], []) xs Seq.:< rest
      | Just (Span ("", ["csl-right-inline"], []) _) <- Seq.lookup 0 rest
      , null xs || last xs /= Space -> Many (Span a (xs ++ [Space]) Seq.<| rest)
    _ -> ils
  sopts = C.styleOptions st
  result = C.citeproc C.defaultCiteprocOptions { C.linkCitations = False, C.linkBibliography = True } st mblang (prepareReferences refs) []
  entries = mconcat [ PB.divWith ("ref-" <> i, ["csl-entry"], []) (PB.para (space o)) | (i, o) <- C.resultBibliography result ]
  kvs = [ ("entry-spacing", T.pack (show n)) | Just n <- [C.styleEntrySpacing sopts] ]
     ++ [ ("line-spacing", T.pack (show n)) | Just n <- [C.styleLineSpacing sopts], n > 1 ]
  classes = "references" : "csl-bib-body" : [ "hanging-indent" | C.styleHangingIndent sopts ]

-- | The style and the references of the last call, each with its text as the key. Both are immutable values.
lastStyle :: IORef (Maybe (Maybe B.ByteString, C.Style Inlines))
lastStyle = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastStyle #-}
lastReferences :: IORef (Maybe (B.ByteString, [C.Reference Inlines]))
lastReferences = unsafePerformIO (newIORef Nothing)
{-# NOINLINE lastReferences #-}

keep :: Eq k => IORef (Maybe (k, v)) -> k -> IO v -> IO v
keep ref k make = readIORef ref >>= \held -> case held of
  Just (k', v) | k == k' -> pure v
  _ -> make >>= \v -> v <$ writeIORef ref (Just (k, v))

-- | Two small calls. The snapshot keeps what they evaluate: the default style and locale.
foreign export ccall warmUp :: IO ()
warmUp :: IO ()
warmUp = do
  let items = $(embedFile "data/warm-up.json")
      cites = $(embedFile "data/warm-up-citations.json")
      with b g = BU.unsafeUseAsCStringLen b (uncurry g)
      none = -1
  with items $ \ip il -> with cites $ \cp cl -> do
    renderBibliography ip il nullPtr none nullPtr none >>= free
    renderCitations cp cl ip il nullPtr none nullPtr none 0 >>= free
