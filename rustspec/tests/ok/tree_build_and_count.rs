struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum Tree {
    Leaf(D),
    Node(Box<Tree>, i32, Box<Tree>),
}

fn tree(n: i32, id: i32) -> Tree {
    if n == 0 {
        Tree::Leaf(D { id: id })
    } else {
        Tree::Node(Box::new(tree(n - 1, id * 2)), n, Box::new(tree(n - 1, id * 2 + 1)))
    }
}

fn count(t: Tree) -> i32 {
    match t {
        Tree::Leaf(d) => 1,
        Tree::Node(l, n, r) => count(*l) + n + count(*r),
    }
}

fn main() {
    let t = tree(2, 1);
    println!("{}", count(t));
}
