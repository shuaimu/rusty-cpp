struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) -> bool {
    println!("{}", 10);
    true
}

fn run(c: bool) {
    let x = D { id: 1 };
    let r = c && eat(x);
    println!("{}", r);
}

// A move in the right side of `&&` happens only if it runs.
fn main() {
    run(true);
    run(false);
}
