local M = {}

-- Build a patch of everything in root that differs from `base`: staged,
-- unstaged, and untracked files. A temporary index leaves the real index
-- untouched. The base is the commit T3 used for the worktree.
function M.generate(root, base, cb)
  local index = vim.fn.tempname()
  local env = { GIT_INDEX_FILE = index }
  vim.system({ 'git', 'read-tree', base or 'HEAD' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(read)
    if read.code ~= 0 then
      os.remove(index)
      cb(nil)
      return
    end
    vim.system({ 'git', 'add', '-A', '.' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(add)
      if add.code ~= 0 then
        os.remove(index)
        cb(nil)
        return
      end
      vim.system({ 'git', 'diff', '--cached', '--binary' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(diff)
        os.remove(index)
        local patch = (diff.code == 0 and diff.stdout ~= '') and diff.stdout or nil
        cb(patch)
      end))
    end))
  end))
end

-- Create a commit object containing the full local state (staged, unstaged,
-- untracked) without touching HEAD or the index. T3 can base a worktree on it.
function M.commit(root, cb)
  local index = vim.fn.tempname()
  local env = { GIT_INDEX_FILE = index }
  local function finish(sha)
    os.remove(index)
    cb(sha)
  end
  vim.system({ 'git', 'read-tree', 'HEAD' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(read)
    if read.code ~= 0 then finish(nil) return end
    vim.system({ 'git', 'add', '-A', '.' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(add)
      if add.code ~= 0 then finish(nil) return end
      vim.system({ 'git', 'write-tree' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(tree)
        local sha_tree = vim.trim(tree.stdout or '')
        if tree.code ~= 0 or sha_tree == '' then finish(nil) return end
        local args = { '-c', 'user.name=t3courier', '-c', 'user.email=t3courier@local',
          'commit-tree', sha_tree, '-m', 't3courier local snapshot' }
        vim.system({ 'git', 'rev-parse', 'HEAD' }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(head)
          if head.code == 0 and vim.trim(head.stdout or '') ~= '' then
            table.insert(args, 7, '-p')
            table.insert(args, 8, vim.trim(head.stdout))
          end
          vim.system({ 'git', unpack(args) }, { cwd = root, text = true, env = env }, vim.schedule_wrap(function(commit)
            finish(commit.code == 0 and vim.trim(commit.stdout or '') or nil)
          end))
        end))
      end))
    end))
  end))
end

function M.apply(worktree, patch, cb)
  local path = vim.fn.tempname() .. '.patch'
  local file = io.open(path, 'wb')
  if not file then cb(false, 'could not write patch') return end
  file:write(patch)
  file:close()
  vim.system({ 'git', 'apply', '--3way', '--whitespace=nowarn', path }, { cwd = worktree, text = true }, vim.schedule_wrap(function(out)
    os.remove(path)
    cb(out.code == 0, out.code == 0 and nil or vim.trim(out.stderr or out.stdout or 'git apply failed'))
  end))
end

return M
